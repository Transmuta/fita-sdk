package fita

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

const testKey = "fita_br_sec_test1234567890"

// TestMain removes the FITA_ variables from the environment (they win over the code) and, when the test runs as a
// child process (FITA_FIXTURE), plays the role of the app of that scenario.
func TestMain(m *testing.M) {
	if name := os.Getenv("FITA_FIXTURE"); name != "" {
		runFixture(name)
		return
	}
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "FITA_") && !strings.HasPrefix(kv, "FITA_CONTRACT=") {
			os.Unsetenv(strings.SplitN(kv, "=", 2)[0])
		}
	}
	os.Exit(m.Run())
}

type received struct {
	Method  string
	Path    string
	Query   string
	Headers http.Header
	Body    string
}

func (r received) json(t *testing.T) any {
	t.Helper()
	return decodeJSON(t, []byte(r.Body))
}

// fakeIngest is a fake ingest server, on the machine itself: it keeps what arrives and answers as Fita
// does.
type fakeIngest struct {
	*httptest.Server
	mu       sync.Mutex
	received []received
	rules    []any
	etag     string
	status   map[string]int
	headers  map[string]map[string]string
	delay    time.Duration
}

func newFakeIngest(t *testing.T) *fakeIngest {
	f := &fakeIngest{etag: `"v1"`, status: map[string]int{}, headers: map[string]map[string]string{}, rules: []any{}}
	f.Server = httptest.NewServer(http.HandlerFunc(f.handle))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeIngest) handle(w http.ResponseWriter, r *http.Request) {
	var body io.Reader = r.Body
	if r.Header.Get("content-encoding") == "gzip" {
		zr, err := gzip.NewReader(r.Body)
		if err == nil {
			body = zr
		}
	}
	raw, _ := io.ReadAll(body)
	f.mu.Lock()
	f.received = append(f.received, received{r.Method, r.URL.Path, r.URL.RawQuery, r.Header.Clone(), string(raw)})
	delay, forced, extra, rules, etag := f.delay, f.status[r.URL.Path], f.headers[r.URL.Path], f.rules, f.etag
	f.mu.Unlock()
	if delay > 0 {
		time.Sleep(delay)
	}
	w.Header().Set("content-type", "application/json")
	if forced != 0 {
		for k, v := range extra {
			w.Header().Set(k, v)
		}
		w.WriteHeader(forced)
		_, _ = w.Write([]byte(`{"error":{"code":"forced","message":"test"}}`))
		return
	}
	switch {
	case r.URL.Path == "/v1/flags/rules":
		if r.Header.Get("if-none-match") == etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		out, _ := json.Marshal(map[string]any{"flags": rules})
		w.Header().Set("etag", etag)
		_, _ = w.Write(out)
	case strings.HasPrefix(r.URL.Path, "/api/"):
		_, _ = w.Write([]byte(`{"id":"x"}`))
	default:
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{"accepted":1}`))
	}
}

func (f *fakeIngest) set(fn func(f *fakeIngest)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	fn(f)
}

func (f *fakeIngest) at(path string) []received {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []received
	for _, r := range f.received {
		if r.Path == path {
			out = append(out, r)
		}
	}
	return out
}

func (f *fakeIngest) waitFor(t *testing.T, path string, count int) []received {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if found := f.at(path); len(found) >= count {
			return found
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("expected %d at %s, got %d", count, path, len(f.at(path)))
	return nil
}

// items are the items of every JSON list that arrived at path.
func (f *fakeIngest) items(t *testing.T, path string) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, r := range f.at(path) {
		for _, it := range r.json(t).([]any) {
			out = append(out, it.(map[string]any))
		}
	}
	return out
}

// event is the event of a Sentry envelope.
func (r received) event(t *testing.T) map[string]any {
	t.Helper()
	lines := strings.Split(r.Body, "\n")
	if len(lines) != 4 {
		t.Fatalf("the envelope does not have three lines: %q", r.Body)
	}
	return decodeJSON(t, []byte(lines[2])).(map[string]any)
}

// testClient starts a client against the fake, with stderr in a buffer.
func testClient(t *testing.T, f *fakeIngest, o Options) (*Client, *syncBuffer) {
	t.Helper()
	c := newClient()
	out := &syncBuffer{}
	c.stderr = out
	if o.Key == "" {
		o.Key = testKey
	}
	if o.Host == "" && f != nil {
		o.Host = f.URL
	}
	if o.FlagsInterval > 0 && o.FlagsInterval < minFlagsInterval {
		c.flagsEvery, o.FlagsInterval = o.FlagsInterval, 0 // faster than an app may ask for
	}
	c.Init(o)
	t.Cleanup(func() { c.Close(time.Second) })
	return c, out
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
