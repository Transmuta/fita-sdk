package fita

// The metrics contract (contract/metrics.json), case by case, on the aggregator that fita.Metric and the
// automatic metrics use.

import (
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"
)

func num(t *testing.T, v any) float64 {
	t.Helper()
	n, err := v.(json.Number).Float64()
	if err != nil {
		t.Fatal(err)
	}
	return n
}

func floats(t *testing.T, v any) []float64 {
	var out []float64
	for _, n := range v.([]any) {
		out = append(out, num(t, n))
	}
	return out
}

// contractPoint is the point in the contract's format, with the empty buckets left out.
func contractPoint(t *testing.T, c map[string]any, p metricPoint) map[string]any {
	t.Helper()
	labels := map[string]any{}
	for _, l := range p.labels {
		labels[l.name] = l.value
	}
	out := map[string]any{"name": p.name, "type": string(p.kind.name()), "unit": p.unit, "labels": labels}
	if p.kind != kindHistogram {
		out["value"] = p.value
		return out
	}
	bounds := c["bounds"].(map[string]any)
	want, ok := bounds[p.unit]
	if !ok {
		want = bounds["default"]
	}
	if !slices.Equal(p.bounds, floats(t, want)) || len(p.counts) != len(p.bounds)+1 {
		t.Fatalf("the buckets of %s: %v (%d counts)", p.name, p.bounds, len(p.counts))
	}
	buckets := map[string]any{}
	for i, n := range p.counts {
		if n > 0 {
			buckets[strconv.Itoa(i)] = n
		}
	}
	out["count"], out["sum"], out["buckets"] = p.count, p.value, buckets
	return out
}

func sortedPoints(t *testing.T, points []map[string]any) []string {
	t.Helper()
	out := []string{}
	for _, p := range points {
		text, err := dumps(p)
		if err != nil {
			t.Fatal(err)
		}
		// the same number written in two ways (5 and 5.0) is the same point
		var plain any
		if err := json.Unmarshal(text, &plain); err != nil {
			t.Fatal(err)
		}
		text, _ = dumps(plain)
		out = append(out, string(text))
	}
	sort.Strings(out)
	return out
}

func TestContractMetricsLimitsAndBounds(t *testing.T) {
	c := contract(t, "metrics.json")
	if metricsInterval != time.Duration(num(t, c["interval_seconds"]))*time.Second {
		t.Fatalf("the interval: %s", metricsInterval)
	}
	l := c["limits"].(map[string]any)
	want := metricLimits{
		names: int(num(t, l["names"])), seriesPerMetric: int(num(t, l["series_per_metric"])), series: int(num(t, l["series"])),
		forget: time.Duration(num(t, l["forget_hours"])) * time.Hour,
		labels: int(num(t, l["labels"])), nameLength: int(num(t, l["name_length"])),
		labelNameLength: int(num(t, l["label_name_length"])), labelValueLength: int(num(t, l["label_value_length"])),
	}
	if defaultMetricLimits != want {
		t.Fatalf("the caps: %+v, want %+v", defaultMetricLimits, want)
	}
	for unit, b := range c["bounds"].(map[string]any) {
		asked := unit
		if unit == "default" {
			asked = "ms"
		}
		if !slices.Equal(boundsOf(asked), floats(t, b)) {
			t.Fatalf("the buckets of %s: %v", unit, boundsOf(asked))
		}
	}
}

func TestContractMetricsMode(t *testing.T) {
	for _, tc := range list(contract(t, "metrics.json")["mode"]) {
		name, _ := dumps(tc)
		t.Run(string(name), func(t *testing.T) {
			option := ""
			if tc["option"] != nil {
				option = fmt.Sprint(tc["option"]) // false and true, as text: in Go, the option is a string
			}
			fromEnv, _ := tc["env"].(string)
			public, _ := tc["public_key"].(bool)
			mode, problems := metricsMode(option, fromEnv, public)
			if mode != tc["expected"] {
				t.Fatalf("got %q, want %q", mode, tc["expected"])
			}
			known := []string{"", "all", "app", "off", "true", "false"}
			if unknown := !slices.Contains(known, strings.ToLower(fromEnv)); unknown != (len(problems) > 0) {
				t.Fatalf("the warnings: %v", problems)
			}
		})
	}
}

func TestContractMetricsAggregate(t *testing.T) {
	c := contract(t, "metrics.json")
	for _, tc := range list(c["aggregate"]) {
		t.Run(tc["name"].(string), func(t *testing.T) {
			limits := defaultMetricLimits
			if l, ok := tc["limits"].(map[string]any); ok {
				for k, v := range l {
					switch n := int(num(t, v)); k {
					case "names":
						limits.names = n
					case "series_per_metric":
						limits.seriesPerMetric = n
					case "series":
						limits.series = n
					default:
						t.Fatalf("a cap the test does not know: %s", k)
					}
				}
			}
			a := newAggregator(makePolicy(RedactOptions{}), func(string, string) {}, limits)
			sent := [][]map[string]any{}
			send := func() {
				points := []map[string]any{}
				for _, p := range a.drain() {
					points = append(points, contractPoint(t, c, p))
				}
				sent = append(sent, points)
			}
			for _, call := range list(tc["calls"]) {
				if call["send"] == true {
					send()
					continue
				}
				// a value that is not a number does not even compile in Go: the closest thing is NaN
				value := math.NaN()
				if n, ok := call["value"].(json.Number); ok {
					value, _ = n.Float64()
				}
				labels, _ := call["labels"].(map[string]any)
				var options []MetricOption
				if kind, ok := call["type"].(string); ok {
					options = append(options, MetricType(kind))
				}
				if unit, ok := call["unit"].(string); ok {
					options = append(options, Unit(unit))
				}
				a.record(call["name"].(string), value, labels, readMetricOptions(options), 1)
			}
			expected := tc["expected"].([]any)
			if len(sent) < len(expected) {
				send()
			}
			if len(sent) != len(expected) {
				t.Fatalf("%d sendings, want %d", len(sent), len(expected))
			}
			for i, want := range expected {
				if got, want := sortedPoints(t, sent[i]), sortedPoints(t, list(want)); !slices.Equal(got, want) {
					t.Fatalf("sending %d:\ngot  %v\nwant %v", i+1, got, want)
				}
			}
		})
	}
}

func TestContractMetricsRequests(t *testing.T) {
	for _, tc := range list(contract(t, "metrics.json")["requests"]) {
		t.Run(tc["name"].(string), func(t *testing.T) {
			r := tc["request"].(map[string]any)
			route, _ := r["route"].(string)
			status := 0
			if n, ok := r["status"].(json.Number); ok {
				status = int(num(t, n))
			}
			got := requestLabels(requestKeyOf(r["method"].(string), route, status))
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
}
