package fita

import (
	"bytes"
	"log"
	"log/slog"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"
)

// ----- fita.Logger -----

func TestLoggerSendsToFitaAndKeepsWritingWhereSlogWrote(t *testing.T) {
	var console bytes.Buffer
	previous, out, flags := slog.Default(), log.Writer(), log.Flags()
	log.SetOutput(&console)
	log.SetFlags(0)
	t.Cleanup(func() {
		slog.SetDefault(previous)
		log.SetOutput(out)
		log.SetFlags(flags)
	})
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Env: "staging"})

	slog.SetDefault(c.Logger())
	if c.Logger().Handler() != slog.Default().Handler() {
		t.Fatal("calling it again would wrap its own handler")
	}
	ctx := c.WithUser(bg, "u_1")
	slog.DebugContext(ctx, "only for Fita")
	slog.InfoContext(ctx, "both", "order", 88231, "password", "must-not-leak")
	log.Printf("through the log package %d", 2)
	slog.With("a", 1).WithGroup("g").Warn("with a group", "b", 2)
	c.Flush(2 * time.Second)

	logs := f.items(t, "/v1/logs")
	if got := strings.Join(messages(logs), ","); got != "only for Fita,both,through the log package 2,with a group" {
		t.Fatalf("what went to Fita: %v", got)
	}
	if logs[1]["user_id"] != "u_1" || logs[1]["password"] != Redacted || logs[1]["logger"] != "slog" {
		t.Fatalf("the log: %v", logs[1])
	}
	want := "INFO both order=88231 password=must-not-leak\nINFO through the log package 2\nWARN with a group a=1 g.b=2\n"
	if console.String() != want {
		t.Fatalf("the console:\n%q\nwant\n%q", console.String(), want)
	}
}

func TestLoggerWrapsTheHandlerTheAppAlreadyHad(t *testing.T) {
	var app bytes.Buffer
	previous := slog.Default()
	t.Cleanup(func() { slog.SetDefault(previous) })
	slog.SetDefault(slog.New(slog.NewJSONHandler(&app, nil)))
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	slog.SetDefault(c.Logger())
	slog.Info("order confirmed")
	c.Flush(2 * time.Second)
	if !strings.Contains(app.String(), `"msg":"order confirmed"`) || len(f.items(t, "/v1/logs")) != 1 {
		t.Fatalf("the app's handler: %q", app.String())
	}
}

// ----- the region -----

func TestTheRegionOfTheKeyWinsAndADifferentOneWarnsOnce(t *testing.T) {
	f := newFakeIngest(t)
	_, out := testClient(t, f, Options{Region: "us"})
	if !strings.Contains(out.String(), "the key belongs to the region br: using the key's") {
		t.Fatalf("the warning: %q", out.String())
	}
	_, out = testClient(t, f, Options{Region: "xx"})
	if !strings.Contains(out.String(), `the region "xx" does not exist`) {
		t.Fatalf("the warning: %q", out.String())
	}
	_, out = testClient(t, f, Options{Region: "BR", Release: "v1"})
	if out.String() != "" {
		t.Fatalf("the same region does not warn: %q", out.String())
	}
	// without a host, the address is the one of the key's region
	c := newClient()
	c.stderr = &syncBuffer{}
	c.Init(Options{Key: "fita_de_sec_test1234567890", Region: "br"})
	t.Cleanup(func() { c.Close(0) })
	if host := c.cfg.Load().host; host != "https://in-de.fita.sh" {
		t.Fatalf("the address: %s", host)
	}
}

// ----- the batch -----

func TestTheBatchCanBeSmallerButNotBiggerThanTheDefault(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Batch: Batch{MaxItems: 2, Interval: 50 * time.Millisecond}})
	for i := 0; i < 5; i++ {
		c.Info(bg, "x", nil)
	}
	c.Flush(2 * time.Second)
	if n := len(f.at("/v1/logs")); n != 3 {
		t.Fatalf("expected 3 batches (2, 2 and 1), got %d", n)
	}

	got, warnings := batchLimits(Batch{Interval: time.Millisecond, MaxItems: 9999, MaxBytes: 50 * 1024 * 1024})
	if got != (Batch{Interval: 100 * time.Millisecond, MaxItems: 500, MaxBytes: 1024 * 1024}) || len(warnings) != 3 {
		t.Fatalf("the cap: %+v %v", got, warnings)
	}
	got, warnings = batchLimits(Batch{Interval: time.Hour, MaxItems: -1, MaxBytes: 10})
	if got != (Batch{Interval: 60 * time.Second, MaxItems: 1, MaxBytes: 1024}) || len(warnings) != 3 {
		t.Fatalf("the floor: %+v %v", got, warnings)
	}
	if got, warnings = batchLimits(Batch{}); got != (Batch{Interval: time.Second, MaxItems: 500, MaxBytes: 1024 * 1024}) || len(warnings) != 0 {
		t.Fatalf("the default: %+v %v", got, warnings)
	}
	_, out := testClient(t, f, Options{Batch: Batch{MaxItems: 9999}})
	if !strings.Contains(out.String(), "Batch.MaxItems of 9999 is over the cap: using 500") {
		t.Fatalf("the warning: %q", out.String())
	}
}

// ----- the service -----

func TestTheServiceIsTheOptionThenOTELServiceNameThenTheBinary(t *testing.T) {
	f := newFakeIngest(t)
	t.Setenv("OTEL_SERVICE_NAME", "from-otel")
	c, _ := testClient(t, f, Options{})
	if s := c.cfg.Load().service; s != "from-otel" {
		t.Fatalf("OTEL_SERVICE_NAME: %s", s)
	}
	c, _ = testClient(t, f, Options{Service: "from-option"})
	if s := c.cfg.Load().service; s != "from-option" {
		t.Fatalf("the option: %s", s)
	}
	cases := map[string][]string{
		"api":      {"github.com/shop/checkout/cmd/api", "github.com/shop/checkout"},
		"checkout": {"github.com/shop/checkout/v2", ""},
		"worker":   {"command-line-arguments", "example.com/worker"},
		"shop":     {"shop.test", "shop"},
		"":         {"", ""},
	}
	for want, paths := range cases {
		if got := serviceFromPaths(paths...); got != want {
			t.Fatalf("%v: got %q, want %q", paths, got, want)
		}
	}
}

// ----- the sampling -----

func TestTheSampleRateOfInit(t *testing.T) {
	cases := []struct {
		raw    string
		option float64
		rate   float64
		ok     bool
	}{
		{"", 0, 0, false},
		{"", 0.2, 0.2, true},
		{"", -1, 0, true},
		{"", 3, 1, true},
		{"0", 0.5, 0, true},
		{"0.3", 0.5, 0.3, true},
		{"x", 0.5, 0.5, true},
	}
	for _, tc := range cases {
		rate, ok, _ := sampleRate(tc.raw, tc.option)
		if rate != tc.rate || ok != tc.ok {
			t.Fatalf("%q %v: got %v %v", tc.raw, tc.option, rate, ok)
		}
	}
	f := newFakeIngest(t)
	t.Setenv("FITA_SAMPLE_RATE", "0.1")
	c, _ := testClient(t, f, Options{SampleRate: 0.5})
	if rate, ok := c.sink.SampleRate(); rate != 0.1 || !ok {
		t.Fatalf("the variable wins: %v %v", rate, ok)
	}
}

// ----- off -----

func TestDisabledTurnsEverythingOff(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Disabled: true})
	c.Info(bg, "x", nil)
	c.CaptureError(bg, errTest, nil)
	c.Flush(time.Second)
	if c.cfg.Load() != nil || len(f.received) != 0 {
		t.Fatal("it started")
	}
}

var errTest = &gatewayError{}

// ----- the message does not leak the sensitive field -----

// In slog, the message is the text the app wrote: nothing builds it from the fields. A field with a sensitive name
// is hidden, and so is a secret parameter written in the text itself.
func TestTheSlogMessageDoesNotLeakTheSensitiveField(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	logger := slog.New(c.SlogHandler(nil))
	logger.Info("login password=secret-123", "password", "secret-123", slog.Group("order", "token", "secret-123"))
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	if len(logs) != 1 || logs[0]["message"] != "login password="+Redacted || logs[0]["password"] != Redacted {
		t.Fatalf("the log: %v", logs)
	}
	for _, r := range f.at("/v1/logs") {
		if strings.Contains(r.Body, "secret-123") {
			t.Fatalf("the password went out: %s", r.Body)
		}
	}
}

// ----- slog's groups -----

func TestSlogGroupsAndEmptyAttributesFollowTheSlogRules(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	h := c.SlogHandler(nil)
	if h.WithGroup("") != h || h.WithAttrs(nil) != h {
		t.Fatal("a group without a name and an empty list do not change the handler")
	}
	logger := slog.New(h).With("a", 1).WithGroup("g").With("b", 2).WithGroup("h")
	logger.Info("x", "c", 3, "", "no name", slog.Group("empty"), slog.Group("", slog.Int("loose", 4)))
	c.Flush(2 * time.Second)
	got := f.items(t, "/v1/logs")[0]
	want := map[string]any{"b": 2, "h": map[string]any{"c": 3, "loose": 4}}
	if !sameJSON(t, got["g"], want) || !sameJSON(t, got["a"], 1) {
		t.Fatalf("the fields: %v", got)
	}
}

// ----- SIGTERM -----

func TestAfterTheCloseTheSIGTERMIsTheAppsAgain(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix signals")
	}
	app := make(chan os.Signal, 1)
	signal.Notify(app, syscall.SIGTERM)
	defer signal.Stop(app)
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{HandleSIGTERM: true})
	c.Close(time.Second)
	self, _ := os.FindProcess(os.Getpid())
	_ = self.Signal(syscall.SIGTERM)
	<-app
	// if the SDK still had the signal, it would end this process
	time.Sleep(50 * time.Millisecond)
}

// ----- the address -----

func TestTheHostThatIsNotAnAddressIsRefused(t *testing.T) {
	for raw, want := range map[string]string{
		"":                                  "",
		"https://in-br.fita.sh\x00":         "",
		"https://":                          "",
		"https://[fe80::1]":                 "",
		"https://example.com:99999":         "",
		"https://exam_ple.com":              "",
		"https://example.com:443/":          "https://example.com",
		"http://[::1]:8080":                 "http://[::1]:8080",
		"https://user:password@example.com": "",
	} {
		if got := safeHost(raw); got != want {
			t.Errorf("%q became %q, want %q", raw, got, want)
		}
	}
}
