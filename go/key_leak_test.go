package fita

// The key does not show up in anything the app or the SDK writes: the %v of the client, the configuration and the
// options, a panic with one of them, a warning, the JSON or slog.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log/slog"
	"strings"
	"testing"
)

const leakKey = "fita_br_sec_leaked1234567890"

func written(v any) string {
	var b strings.Builder
	for _, format := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%d"} {
		fmt.Fprintf(&b, format+"\n", v)
	}
	raw, err := json.Marshal(v)
	fmt.Fprintf(&b, "%s %v\n", raw, err)
	var log bytes.Buffer
	slog.New(slog.NewTextHandler(&log, nil)).Info("x", "amount", v)
	slog.New(slog.NewJSONHandler(&log, nil)).Info("x", "amount", v)
	b.Write(log.Bytes())
	return b.String()
}

func noKey(t *testing.T, what, text string) {
	t.Helper()
	// the %x of a text is the text in hexadecimal
	for _, form := range []string{leakKey, fmt.Sprintf("%x", leakKey)} {
		if i := strings.Index(text, form); i >= 0 {
			t.Errorf("the key shows up in %s: …%s", what, text[max(0, i-120):i])
			return
		}
	}
}

func TestTheKeyIsNotInWhatTheAppPrints(t *testing.T) {
	f := newFakeIngest(t)
	o := Options{Key: leakKey, Host: f.URL, Service: "shop"}
	c, out := testClient(t, f, o)
	c.Info(bg, "x", nil)
	c.Metric("queue", 1, nil)
	cfg := c.cfg.Load()
	values := map[string]any{
		"the client": c, "the configuration": cfg, "the configuration by value": *cfg, "the key": cfg.key, "the key by pointer": &cfg.key,
		"the options": o, "the options by pointer": &o, "the options inside a map": map[string]any{"fita": o},
	}
	for what, v := range values {
		noKey(t, what, written(v))
	}
	if got := fmt.Sprintf("%+v %v", c, newClient()); got != "fita.Client(shop, production) fita.Client(off)" {
		t.Errorf("the client: %s", got)
	}
	var missing *Client
	_ = written(missing)
	c.warn("test", fmt.Sprintf("an error with the key: %s", leakKey))
	func() {
		defer c.guard("test")
		panic(fmt.Errorf("it broke with %+v and %s", o, "Bearer "+leakKey))
	}()
	noKey(t, "the SDK's stderr", out.String())
	if strings.Count(out.String(), Redacted) < 2 {
		t.Fatalf("both warnings go out, without the key: %s", out.String())
	}
}

// Go's network error carries the address, and not the header.
func TestTheNetworkErrorsDoNotCarryTheKey(t *testing.T) {
	headers := map[string]string{"authorization": "Bearer " + leakKey}
	for _, url := range []string{"http://127.0.0.1:1/x", "http:// bad/x", ""} {
		_, _, _, err := httpGet(url, headers)
		_, _, err2 := httpPostJSON(url, headers, nil)
		noKey(t, url, fmt.Sprintf("%+v %+v %+v", err, err2, httpSend(url, headers, nil)))
	}
	// the header Go rejects
	_, _, _, err := httpGet("http://127.0.0.1:1", map[string]string{"authorization": "Bearer " + leakKey + "\n"})
	if err == nil {
		t.Fatal("expected the header error")
	}
	noKey(t, "the header error", fmt.Sprintf("%+v", err))
}

func TestAPanicWithTheClientDoesNotWriteTheKey(t *testing.T) {
	f := newFakeIngest(t)
	for _, name := range []string{"panic-options", "panic-client"} {
		cmd := fixture(t, name, f)
		var stderr strings.Builder
		cmd.Stderr = &stderr
		if code := exitCode(cmd.Run()); code != 2 {
			t.Fatalf("exited with %d: %s", code, stderr.String())
		}
		if !strings.Contains(stderr.String(), "panic: ") {
			t.Fatalf("the stderr: %s", stderr.String())
		}
		if strings.Contains(stderr.String(), testKey) {
			t.Errorf("%s: the key is in stderr: %s", name, stderr.String())
		}
	}
	for _, r := range f.at("/api/1/envelope/") {
		if strings.Contains(r.Body, testKey) {
			t.Errorf("the key went in the error: %s", r.Body)
		}
	}
}
