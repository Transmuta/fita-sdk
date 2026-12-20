package fita

// The text that goes out is always valid Unicode (contract/text.json). Go cuts by character, and so it runs only the
// broken cases in bytes; the cut ones check that no cap splits a character. encoding/json is what repairs the text, and
// here we check the JSON that goes out, with the good item of the batch along with it.

import (
	"errors"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func TestContractTextBroken(t *testing.T) {
	ran := 0
	for _, tc := range list(contract(t, "text.json")["broken"]) {
		units, ok := tc["utf8"].([]any)
		if !ok {
			continue // in UTF-16, for the languages that keep text that way
		}
		ran++
		t.Run(tc["name"].(string), func(t *testing.T) {
			var raw []byte
			for _, n := range units {
				raw = append(raw, byte(num(t, n)))
			}
			text, want := string(raw), tc["expected"].(string)
			f := newFakeIngest(t)
			c, _ := testClient(t, f, Options{Service: text, Release: text, Metrics: "app"})
			c.Info(bg, "the good one", nil)
			c.Info(bg, text, Fields{text: text})
			c.Track(bg, text, Fields{text: text})
			c.Identify(bg, text, Traits{Company: text})
			c.CaptureError(bg, errors.New(text), Fields{text: text})
			c.Metric("good", 1, nil)
			c.Metric(text, 1, Labels{text: text}, Unit(text))
			if !c.Flush(3 * time.Second) {
				t.Fatal("the flush did not finish")
			}
			for _, path := range []string{"/v1/logs", "/v1/events", "/v1/metrics", "/api/1/envelope/"} {
				for _, r := range f.at(path) {
					if !utf8.ValidString(r.Body) {
						t.Fatalf("%s carried an invalid byte: %q", path, r.Body)
					}
				}
			}
			logs := f.items(t, "/v1/logs")
			if len(logs) != 2 || logs[0]["message"] != "the good one" || logs[0]["service"] != want || logs[1]["message"] != want || logs[1][want] != want || logs[1]["release"] != want {
				t.Fatalf("the logs: %v", logs)
			}
			events := f.items(t, "/v1/events")
			if len(events) != 2 || events[0]["name"] != want || events[0]["properties"].(map[string]any)[want] != want || events[1]["traits"].(map[string]any)["company"] != want {
				t.Fatalf("the events: %v", events)
			}
			lines := strings.Split(f.at("/api/1/envelope/")[0].Body, "\n")
			if n := num(t, decodeJSON(t, []byte(lines[1])).(map[string]any)["length"]); int(n) != len(lines[2]) {
				t.Fatalf("the envelope's length is %v, and the event has %d bytes", n, len(lines[2]))
			}
			event := f.at("/api/1/envelope/")[0].event(t)
			values := event["exception"].(map[string]any)["values"].([]any)
			if values[0].(map[string]any)["value"] != want || event["extra"].(map[string]any)[want] != want {
				t.Fatalf("the error: %v", event)
			}
			points := f.points(t)
			if len(points) != 2 || points[0].Name != "good" || points[1].Name != want || points[1].Labels[want] != want || points[1].Unit != want || points[1].Resource["service.name"] != want {
				t.Fatalf("the metrics: %+v", points)
			}
		})
	}
	if ran < 4 {
		t.Fatalf("only %d cases in bytes", ran)
	}
}

func TestContractTextCut(t *testing.T) {
	for _, tc := range list(contract(t, "text.json")["cut"]) {
		text := tc["text"].(string)
		for limit := range utf8.RuneCountInString(text) + 1 {
			cut := truncate(text, limit)
			if !utf8.ValidString(cut) || !strings.HasPrefix(text, cut) || utf8.RuneCountInString(cut) != limit {
				t.Errorf("%q cut at %d: %q", text, limit, cut)
			}
		}
	}
	long := makePolicy(RedactOptions{}).text(strings.Repeat("a", maxString-1) + "😀😀")
	if long != strings.Repeat("a", maxString-1)+"😀…" {
		t.Errorf("the cut of the long text: %q", long[len(long)-12:])
	}
}
