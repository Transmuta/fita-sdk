package tracing

// OTLP in JSON (POST /v1/traces): the ids in hexadecimal, the times in nanoseconds (as text, because they go
// past JSON's integer), the span kind with OTLP's numbering (the same as Go's), the status with OTLP's
// (which is not the codes package's) and the attributes with the type of each value, already redacted.

import (
	"bytes"
	"encoding/json"
	"math"
	"net/url"
	"sort"
	"strconv"
	"strings"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/querytext"
)

// clean is the main package's redaction.
type clean func(map[string]any) map[string]any

// value is a value in OTLP, or nil for what it does not have.
func value(v any) map[string]any {
	switch x := v.(type) {
	case string:
		return map[string]any{"stringValue": x}
	case bool:
		return map[string]any{"boolValue": x}
	case int:
		return map[string]any{"intValue": strconv.Itoa(x)}
	case int64:
		return map[string]any{"intValue": strconv.FormatInt(x, 10)}
	case uint64:
		return map[string]any{"intValue": strconv.FormatUint(x, 10)}
	case json.Number:
		if i, err := x.Int64(); err == nil {
			return map[string]any{"intValue": strconv.FormatInt(i, 10)}
		}
		if f, err := x.Float64(); err == nil && !math.IsInf(f, 0) {
			return map[string]any{"doubleValue": f}
		}
	case float64:
		if !math.IsInf(x, 0) && !math.IsNaN(x) {
			return map[string]any{"doubleValue": x}
		}
	case []any:
		values := make([]any, 0, len(x))
		for _, item := range x {
			if v := value(item); v != nil {
				values = append(values, v)
			}
		}
		return map[string]any{"arrayValue": map[string]any{"values": values}}
	}
	return nil
}

// attributesMap puts the attributes in the form the redaction reads them.
func attributesMap(kvs []attribute.KeyValue) map[string]any {
	out := make(map[string]any, len(kvs))
	for _, kv := range kvs {
		out[string(kv.Key)] = kv.Value.AsInterface()
	}
	return out
}

// attributes redacts and writes the attributes, in key order.
func attributes(raw map[string]any, c clean) []any {
	cleaned := c(raw)
	out := make([]any, 0, len(cleaned))
	for _, k := range sortedKeys(cleaned) {
		if v := value(cleaned[k]); v != nil {
			out = append(out, map[string]any{"key": k, "value": v})
		}
	}
	return out
}

// cleanText redacts a text that is not an attribute: the names of the span and of the event are the app's, like
// the status message.
func cleanText(s string, c clean) string {
	text, _ := c(map[string]any{"m": s})["m"].(string)
	return text
}

func sortedKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// statusCode is the status in OTLP's numbering.
func statusCode(c codes.Code) int {
	switch c {
	case codes.Ok:
		return 1
	case codes.Error:
		return 2
	}
	return 0
}

// safeAddress is the address of a request the app makes without what can be a secret in its path (a Slack webhook,
// a signed link), as in the breadcrumbs. The query stays, and goes through the redaction by name. The request the app
// receives keeps its own path.
func safeAddress(s sdktrace.ReadOnlySpan) map[string]any {
	attrs := attributesMap(s.Attributes())
	requests, ok := bridge.CurrentSink().(bridge.Requests)
	if !ok || s.SpanKind() != trace.SpanKindClient {
		return attrs
	}
	host := textOf(s.Attributes(), "server.address", "net.peer.name")
	for _, name := range []string{"url.full", "http.url"} {
		raw, _ := attrs[name].(string)
		if u, err := url.Parse(raw); err == nil && u.Host != "" {
			attrs[name], host = requests.CleanAddress(raw), u.Host
		}
	}
	for _, name := range []string{"url.path", "http.target"} {
		if raw, _ := attrs[name].(string); raw != "" {
			full := requests.CleanAddress("https://" + first(host, "x") + raw)
			if u, err := url.Parse(full); err == nil {
				attrs[name] = strings.TrimPrefix(full, "https://"+u.Host)
			}
		}
	}
	return attrs
}

// eventAttributes are those of an event. An error's message goes without the values of a database row.
func eventAttributes(e sdktrace.Event) map[string]any {
	attrs := attributesMap(e.Attributes)
	if text, ok := attrs["exception.message"].(string); ok {
		attrs["exception.message"] = withoutRows(text)
	}
	return attrs
}

func withoutRows(text string) string {
	if errors, ok := bridge.CurrentSink().(bridge.Errors); ok {
		return errors.WithoutRows(text)
	}
	return text
}

// span is a span in OTLP, with each of the app's texts already redacted.
func span(s sdktrace.ReadOnlySpan, c clean) map[string]any {
	sc := s.SpanContext()
	events := make([]any, 0, len(s.Events()))
	for _, e := range s.Events() {
		events = append(events, map[string]any{
			"timeUnixNano": strconv.FormatInt(e.Time.UnixNano(), 10),
			"name":         cleanText(e.Name, c),
			"attributes":   attributes(eventAttributes(e), c),
		})
	}
	end := s.EndTime()
	if end.IsZero() {
		end = s.StartTime()
	}
	status := map[string]any{"code": statusCode(s.Status().Code)}
	if d := s.Status().Description; d != "" {
		status["message"] = cleanText(withoutRows(d), c)
	}
	attrs := safeAddress(s)
	// before the redaction, which can cut the text: whatever instrumentation made the span, its query goes with no values
	name := querytext.HideSpan(s.Name(), attrs)
	out := map[string]any{
		"traceId":           sc.TraceID().String(),
		"spanId":            sc.SpanID().String(),
		"name":              cleanText(name, c),
		"kind":              int(s.SpanKind()),
		"startTimeUnixNano": strconv.FormatInt(s.StartTime().UnixNano(), 10),
		"endTimeUnixNano":   strconv.FormatInt(end.UnixNano(), 10),
		"attributes":        attributes(attrs, c),
		"events":            events,
		"status":            status,
	}
	if p := s.Parent(); p.IsValid() {
		out["parentSpanId"] = p.SpanID().String()
	}
	return out
}

// resourceSpans puts the spans together in a resourceSpans, by instrumentation scope.
func resourceSpans(spans []sdktrace.ReadOnlySpan, resource map[string]any, c clean) map[string]any {
	type group struct {
		scope map[string]any
		spans []any
	}
	var order []string
	groups := map[string]*group{}
	for _, s := range spans {
		scope := s.InstrumentationScope()
		key := scope.Name + "@" + scope.Version
		g := groups[key]
		if g == nil {
			sc := map[string]any{"name": scope.Name}
			if scope.Version != "" {
				sc["version"] = scope.Version
			}
			g = &group{scope: sc}
			groups[key] = g
			order = append(order, key)
		}
		g.spans = append(g.spans, span(s, c))
	}
	scopeSpans := make([]any, 0, len(order))
	for _, k := range order {
		scopeSpans = append(scopeSpans, map[string]any{"scope": groups[k].scope, "spans": groups[k].spans})
	}
	return map[string]any{"resource": map[string]any{"attributes": attributes(resource, c)}, "scopeSpans": scopeSpans}
}

// encode is compact JSON, without escaping <, > and &, as the main package writes it.
func encode(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimRight(buf.Bytes(), "\n"), nil
}
