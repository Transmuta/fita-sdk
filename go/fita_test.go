package fita

// The package functions, which are what almost every app calls: each one talks to the default client, with the user
// of ctx.

import (
	"bytes"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"testing"
	"time"

	"fita.sh/go/internal/hook"
)

// asDefault puts c in place of the default client.
func asDefault(t *testing.T, c *Client) {
	t.Helper()
	previous := std
	std = c
	t.Cleanup(func() { std = previous })
}

func TestThePackageFunctionsTalkToTheDefaultClient(t *testing.T) {
	f := newFakeIngest(t)
	color := toggle("color", true)
	color["kind"] = "config"
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("free-shipping", true), color} })
	asDefault(t, newClient())
	if Default() != std {
		t.Fatal("Default is the client behind the package functions")
	}
	Init(Options{Key: testKey, Host: f.URL, LogLevel: "debug"})
	if !Ready(5 * time.Second) {
		t.Fatal("the rules did not arrive")
	}
	ctx := WithUser(bg, "u_1")
	if !Flag(ctx, "free-shipping", false) || Variant(ctx, "color", "x") != "true" {
		t.Fatal("the flag and the variant")
	}
	Debug(ctx, "d", nil)
	Info(ctx, "i", nil)
	Warn(ctx, "w", nil)
	Error(ctx, "e", nil)
	var app bytes.Buffer
	slog.New(SlogHandler(slog.NewTextHandler(&app, nil))).InfoContext(ctx, "through slog")
	Logger().DebugContext(ctx, "through the logger")
	Identify(ctx, "u_1", Traits{Email: "ana@example.com"})
	Track(ctx, "purchased", nil)
	Metric("queue", 3, nil)
	if len(AllFlags(ctx)) != 2 || len(BrowserFlags(ctx)) != 0 {
		t.Fatal("every flag")
	}
	if CaptureError(ctx, errors.New("it fell over"), nil) == "" {
		t.Fatal("the error id")
	}
	if !Flush(2 * time.Second) {
		t.Fatal("the flush did not finish")
	}

	var logs []string
	for _, l := range f.items(t, "/v1/logs") {
		logs = append(logs, fmt.Sprint(l["level"], " ", l["message"], " ", l["user_id"]))
	}
	if got := strings.Join(logs, ","); got != "debug d u_1,info i u_1,warn w u_1,error e u_1,info through slog u_1,debug through the logger u_1" {
		t.Fatalf("the logs: %s", got)
	}
	if !strings.Contains(app.String(), "through slog") {
		t.Fatalf("the app's handler: %q", app.String())
	}
	var events []string
	for _, e := range f.items(t, "/v1/events") {
		events = append(events, fmt.Sprint(e["type"], " ", e["person_id"]))
	}
	if got := strings.Join(events, ","); got != "exposure u_1,exposure u_1,identify u_1,event u_1" {
		t.Fatalf("the events: %s", got)
	}
	if points := f.points(t); len(points) != 1 || points[0].Value != 3 {
		t.Fatalf("the metric: %+v", points)
	}
	if ev := f.at("/api/1/envelope/")[0].event(t); ev["user"].(map[string]any)["email"] != "ana@example.com" {
		t.Fatalf("the error: %v", ev["user"])
	}
	if !Close(time.Second) || !Flag(ctx, "free-shipping", false) || Variant(ctx, "color", "x") != "true" {
		t.Fatal("after Close, the last rules stand")
	}
}

func TestNewIsAClientApartFromTheDefaultOne(t *testing.T) {
	f := newFakeIngest(t)
	c := New(Options{Key: testKey, Host: f.URL, Service: "separate"})
	t.Cleanup(func() { c.Close(time.Second) })
	Info(bg, "through the default one, which did not start", nil)
	c.Info(bg, "through the other one", nil)
	c.Flush(2 * time.Second)
	if logs := f.items(t, "/v1/logs"); len(logs) != 1 || logs[0]["message"] != "through the other one" || logs[0]["service"] != "separate" {
		t.Fatalf("the logs: %v", logs)
	}
}

// panicThrough runs fn with defer fita.Recover() and returns the panic that went through it.
func panicThrough(recoverer func(), fn func()) (v any) {
	defer func() { v = recover() }()
	defer recoverer()
	fn()
	return nil
}

func TestRecoverSendsThePanicOnceAndPanicsAgainWithTheSameValue(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	asDefault(t, c)
	if v := panicThrough(Recover, func() {}); v != nil {
		t.Fatalf("without a panic, Recover does nothing: %v", v)
	}
	boom := errors.New("it broke")
	if v := panicThrough(Recover, func() { panic(boom) }); v != any(boom) {
		t.Fatalf("the panic goes on with the same value: %v", v)
	}
	// the middleware around it sees the same panic right after, and does not send it again
	hook.Panic(bg, boom, "http")
	if n := len(f.waitFor(t, "/api/1/envelope/", 1)); n != 1 {
		t.Fatalf("the same panic went %d times", n)
	}
	// a later panic, even with the same text, is another one
	hook.Panic(bg, errors.New("it broke"), "http")
	f.waitFor(t, "/api/1/envelope/", 2)
	// a value that cannot be compared also goes through whole
	if v := panicThrough(c.Recover, func() { panic([]int{7}) }); fmt.Sprint(v) != "[7]" {
		t.Fatalf("the panic with a list: %v", v)
	}
	last := f.waitFor(t, "/api/1/envelope/", 3)[2].event(t)["exception"].(map[string]any)["values"].([]any)[0].(map[string]any)
	if last["type"] != "panic" || last["value"] != "[7]" || last["module"] != nil {
		t.Fatalf("the error of a panic that was not an error: %v", last)
	}
}

// fita.Recover inside a middleware: a panic whose value cannot be compared (a map, a list, a struct with one of them)
// also goes only once.
func TestAPanicThatCannotBeComparedIsSentOnceInsideAMiddleware(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	asDefault(t, c)
	for i, boom := range []any{[]int{7}, map[string]any{"a": 1}, struct{ items []string }{[]string{"x"}}} {
		ctx := hook.Request(bg)
		hook.Panic(ctx, panicThrough(Recover, func() { panic(boom) }), "http")
		c.Flush(2 * time.Second)
		if n := len(f.at("/api/1/envelope/")); n != i+1 {
			t.Fatalf("%T: expected %d errors in total, got %d", boom, i+1, n)
		}
	}
	// another panic, of the same type and in the same goroutine, is another error
	panicThrough(Recover, func() { panic([]int{1}) })
	hook.Panic(bg, []int{2}, "http")
	c.Flush(2 * time.Second)
	if n := len(f.at("/api/1/envelope/")); n != 5 {
		t.Fatalf("the other panic did not go: %d", n)
	}
}

func TestTheOldRepanicsAreForgotten(t *testing.T) {
	repanicMu.Lock()
	clear(repanics) // those of the other tests
	for i := range uint64(maxRepanics + 1) {
		repanics[i+1<<40] = repanic{value: "old", at: time.Now().Add(-time.Hour)}
	}
	repanicMu.Unlock()
	rememberRepanic("new")
	repanicMu.Lock()
	n := len(repanics)
	repanicMu.Unlock()
	if n != 1 || repanicked("other") {
		t.Fatalf("%d stayed, or it recognized the wrong one", n)
	}
	if repanicked("new") {
		t.Fatal("asking forgets the panic, even when it is another one")
	}
}

func TestTheHooksOfTheIntegrations(t *testing.T) {
	f := newFakeIngest(t)
	asDefault(t, newClient())
	if hook.LogEnabled("error") || hook.Fields(bg) != nil || !hook.Flush(time.Second) {
		t.Fatal("when off, nothing goes out")
	}
	std.Init(Options{Key: testKey, Host: f.URL})
	t.Cleanup(func() { std.Close(time.Second) })
	if !hook.LogEnabled("info") || hook.LogEnabled("debug") || hook.LogEnabled("other") {
		t.Fatal("the minimum level in production is info")
	}
	ctx := WithUser(hook.Request(bg), "u_1")
	if got := hook.Fields(ctx); len(got) != 1 || got["user_id"] != "u_1" {
		t.Fatalf("the fields of ctx, without the service's: %v", got)
	}
	err := errors.New("came back from the handler")
	hook.Error(ctx, nil, "gin")
	hook.Error(ctx, err, "gin")
	hook.Error(ctx, fmt.Errorf("again: %w", err), "gin")
	when := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	hook.Log(ctx, "warn", "from zap", map[string]any{"a": 1}, "zap", when)
	hook.Flush(2 * time.Second)
	sent := f.at("/api/1/envelope/")
	if len(sent) != 1 {
		t.Fatalf("the same error goes only once: %d", len(sent))
	}
	last := sent[0].event(t)["exception"].(map[string]any)["values"].([]any)[0].(map[string]any)
	if mech := last["mechanism"].(map[string]any); mech["type"] != "gin" || mech["handled"] != false || last["stacktrace"] != nil {
		t.Fatalf("the framework's error, without a stack: %v", last)
	}
	if l := f.items(t, "/v1/logs")[0]; l["dt"] != "2026-12-01T10:00:00.000Z" || l["logger"] != "zap" || l["user_id"] != "u_1" {
		t.Fatalf("the log: %v", l)
	}
}

func TestThePackageHeartbeatsTalkToTheDefaultClient(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	asDefault(t, c)
	Heartbeat("backup", Took(time.Second))
	if err := WithHeartbeat("report", func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	f.waitFor(t, "/api/1/envelope/", 2)
}
