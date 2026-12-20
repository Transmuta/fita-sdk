// Package testingest is the fake ingest of the integration tests (fitahttp, fitasql and the modules of each
// library): it keeps what arrives and answers as Fita does. Only the tests import it.
package testingest

import (
	"compress/gzip"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"time"
)

// Key is a test secret key.
const Key = "fita_br_sec_test1234567890"

// ClearEnv removes the FITA_ variables from the environment, which would win over the code.
func ClearEnv() {
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "FITA_") || strings.HasPrefix(kv, "OTEL_") {
			os.Unsetenv(strings.SplitN(kv, "=", 2)[0])
		}
	}
}

// Server is the fake ingest.
type Server struct {
	*httptest.Server
	mu    sync.Mutex
	got   map[string][]string
	Rules []any
}

// New starts the ingest. Close it with Close.
func New() *Server {
	s := &Server{got: map[string][]string{}}
	s.Server = httptest.NewServer(http.HandlerFunc(s.handle))
	return s
}

func (s *Server) handle(w http.ResponseWriter, r *http.Request) {
	var body io.Reader = r.Body
	if r.Header.Get("content-encoding") == "gzip" {
		if zr, err := gzip.NewReader(r.Body); err == nil {
			body = zr
		}
	}
	raw, _ := io.ReadAll(body)
	s.mu.Lock()
	s.got[r.URL.Path] = append(s.got[r.URL.Path], string(raw))
	rules := s.Rules
	s.mu.Unlock()
	w.Header().Set("content-type", "application/json")
	switch {
	case r.URL.Path == "/v1/flags/rules":
		if rules == nil {
			rules = []any{}
		}
		out, _ := json.Marshal(map[string]any{"flags": rules})
		_, _ = w.Write(out)
	case strings.HasPrefix(r.URL.Path, "/api/"):
		_, _ = w.Write([]byte(`{"id":"x"}`))
	default:
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{"accepted":1}`))
	}
}

// Reset forgets what arrived.
func (s *Server) Reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.got = map[string][]string{}
}

// Bodies are the bodies that arrived at path.
func (s *Server) Bodies(path string) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.got[path]...)
}

// Logs are the logs that arrived.
func (s *Server) Logs() []map[string]any {
	var out []map[string]any
	for _, b := range s.Bodies("/v1/logs") {
		var batch []map[string]any
		_ = json.Unmarshal([]byte(b), &batch)
		out = append(out, batch...)
	}
	return out
}

// Errors are the events of the Sentry envelopes that arrived.
func (s *Server) Errors() []map[string]any {
	var out []map[string]any
	for _, b := range s.Bodies("/api/1/envelope/") {
		lines := strings.Split(b, "\n")
		if len(lines) < 3 {
			continue
		}
		var ev map[string]any
		if json.Unmarshal([]byte(lines[2]), &ev) == nil {
			out = append(out, ev)
		}
	}
	return out
}

// ErrorValue is the message of the last error in an event's chain.
func ErrorValue(ev map[string]any) string {
	exc, _ := ev["exception"].(map[string]any)
	values, _ := exc["values"].([]any)
	if len(values) == 0 {
		return ""
	}
	last, _ := values[len(values)-1].(map[string]any)
	v, _ := last["value"].(string)
	return v
}

// Span is an OTLP span that arrived, with its attributes already read.
type Span struct {
	TraceID      string
	SpanID       string
	ParentSpanID string
	Name         string
	Kind         int
	Status       int
	Attributes   map[string]any
}

// Spans are the spans that arrived.
func (s *Server) Spans() []Span {
	var out []Span
	for _, b := range s.Bodies("/v1/traces") {
		var doc struct {
			ResourceSpans []struct {
				ScopeSpans []struct {
					Spans []struct {
						TraceID      string `json:"traceId"`
						SpanID       string `json:"spanId"`
						ParentSpanID string `json:"parentSpanId"`
						Name         string `json:"name"`
						Kind         int    `json:"kind"`
						Status       struct {
							Code int `json:"code"`
						} `json:"status"`
						Attributes []struct {
							Key   string         `json:"key"`
							Value map[string]any `json:"value"`
						} `json:"attributes"`
					} `json:"spans"`
				} `json:"scopeSpans"`
			} `json:"resourceSpans"`
		}
		if json.Unmarshal([]byte(b), &doc) != nil {
			continue
		}
		for _, rs := range doc.ResourceSpans {
			for _, ss := range rs.ScopeSpans {
				for _, sp := range ss.Spans {
					attrs := map[string]any{}
					for _, a := range sp.Attributes {
						for _, v := range a.Value {
							attrs[a.Key] = v
						}
					}
					out = append(out, Span{sp.TraceID, sp.SpanID, sp.ParentSpanID, sp.Name, sp.Kind, sp.Status.Code, attrs})
				}
			}
		}
	}
	return out
}

// Wait waits until cond is true, for up to 5 s.
func Wait(cond func() bool) bool {
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return true
		}
		time.Sleep(5 * time.Millisecond)
	}
	return cond()
}

// Toggle is an on/off flag, on for everyone.
func Toggle(key string) map[string]any {
	return map[string]any{
		"key": key, "kind": "toggle", "on": true, "fallback": "off", "rest": "off",
		"variants": []any{map[string]any{"key": "on", "value": "true"}, map[string]any{"key": "off", "value": "false"}},
		"rules":    []any{map[string]any{"who": map[string]any{"kind": "everyone"}, "percent": 100, "split": map[string]any{"on": 100}}},
	}
}
