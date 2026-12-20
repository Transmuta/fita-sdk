package fita

// What happens to an item on its way to Fita when something goes wrong: what does not become JSON, the full queue,
// the rejection, development and the end.

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/testingest"
)

func TestTheItemThatIsNotJSONWarnsAndTheOthersFollow(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{})
	c.Info(bg, "malformed", Fields{"n": json.Number("12x")})
	c.Info(bg, "good", nil)
	c.Flush(2 * time.Second)
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "good" {
		t.Fatalf("messages: %v", got)
	}
	if !strings.Contains(out.String(), "could not write the log as JSON") {
		t.Fatalf("the warning: %q", out.String())
	}
}

func TestTheFullQueueWarnsOnceAndTheErrorLogStays(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/logs"] = http.StatusServiceUnavailable })
	c, out := testClient(t, f, Options{BufferBytes: 4000})
	c.Error(bg, "the error stays", nil)
	for range 100 {
		c.Info(bg, strings.Repeat("x", 100), nil)
	}
	if n := strings.Count(out.String(), "the logs queue is full"); n != 1 {
		t.Fatalf("one warning per minute, got %d: %s", n, out.String())
	}
	f.set(func(f *fakeIngest) { f.received = nil; delete(f.status, "/v1/logs") })
	if !c.Flush(5 * time.Second) {
		t.Fatal("the queue did not go out")
	}
	got := messages(f.items(t, "/v1/logs"))
	if got[0] != "the error stays" || len(got) > 40 {
		t.Fatalf("%d stayed, and the first one is %q", len(got), got[0])
	}
}

func TestEachRefusalSaysWhatToDo(t *testing.T) {
	for status, want := range map[int]string{
		http.StatusUnauthorized: "the key was rejected; check FITA_KEY",
		http.StatusForbidden:    "rejected (forced): the plan does not include the product",
		http.StatusBadRequest:   "rejected (400 forced)",
	} {
		f := newFakeIngest(t)
		f.set(func(f *fakeIngest) { f.status["/v1/events"] = status })
		c, out := testClient(t, f, Options{})
		c.Track(bg, "purchased", nil)
		c.Flush(2 * time.Second)
		// the warning goes out in the sending goroutine, right after the queue empties
		if !testingest.Wait(func() bool { return strings.Contains(out.String(), "events: "+want) }) {
			t.Fatalf("%d: %q", status, out.String())
		}
	}
}

func TestInDevelopmentTheSpansStayToo(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Env: "development"})
	bridge.CurrentSink().SendSpans([]byte(`{}`))
	c.Flush(time.Second)
	if len(f.at("/v1/traces")) != 0 || !strings.Contains(out.String(), "(development, not sent) trace") {
		t.Fatalf("stderr: %q", out.String())
	}
	if c.Ready(time.Hour) {
		t.Fatal("in development the rules do not come, and Ready does not wait")
	}
}

func TestTheSpanAfterTheCloseGoesNowhere(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	sink := bridge.CurrentSink()
	c.Close(time.Second)
	sink.SendSpans([]byte(`{}`))
	time.Sleep(20 * time.Millisecond)
	if n := len(f.at("/v1/traces")); n != 0 {
		t.Fatalf("%d went out", n)
	}
}

func TestACleanupThatBreaksDoesNotStopTheClose(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	ran := false
	c.cleanups = append(c.cleanups, func() { ran = true }, func() { panic("it broke") })
	if !c.Close(time.Second) || !ran || c.cfg.Load() != nil || !c.Close(time.Second) {
		t.Fatal("Close finishes, and calling it again does nothing")
	}
}

func TestAnUnknownLogLevelWarnsAndKeepsTheDefault(t *testing.T) {
	f := newFakeIngest(t)
	for environment, want := range map[string]int{"production": levels["info"], "staging": levels["debug"]} {
		c, out := testClient(t, f, Options{Env: environment, LogLevel: "loud"})
		if c.cfg.Load().minLevel != want || !strings.Contains(out.String(), `the level "loud" does not exist`) {
			t.Fatalf("%s: level %d, warning %q", environment, c.cfg.Load().minLevel, out.String())
		}
	}
}

func TestTheReleaseComesFromThePlatform(t *testing.T) {
	for _, name := range releaseVars {
		t.Setenv(name, "")
	}
	t.Setenv("CI_COMMIT_SHA", "abc123")
	if got := findRelease(""); got != "abc123" {
		t.Fatalf("the version: %q", got)
	}
	if got := findRelease("2.0"); got != "2.0" {
		t.Fatalf("the option wins: %q", got)
	}
}

// The app's stderr may be closed, and what the SDK writes to it is no reason to take the app down.
type brokenWriter struct{}

func (brokenWriter) Write([]byte) (int, error) { panic("stderr closed") }

func TestABrokenStderrDoesNotReachTheApp(t *testing.T) {
	c := newClient()
	c.stderr = brokenWriter{}
	c.Init(Options{Key: "malformed"})
	c.Info(bg, "x", nil)
}
