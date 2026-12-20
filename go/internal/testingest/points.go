package testingest

import (
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"time"
)

// Point is an OTLP point that arrived, without the nesting.
type Point struct {
	Name        string
	Kind        string // gauge, sum or histogram
	Unit        string
	Temporality int
	Monotonic   bool
	Labels      map[string]string
	Resource    map[string]string
	Value       float64 // in a histogram, the sum
	Count       uint64
	Counts      []uint64
	Start, Time time.Time
}

type otlpAttributes []struct {
	Key   string `json:"key"`
	Value struct {
		StringValue string `json:"stringValue"`
	} `json:"value"`
}

func (a otlpAttributes) read() map[string]string {
	out := map[string]string{}
	for _, kv := range a {
		out[kv.Key] = kv.Value.StringValue
	}
	return out
}

type otlpData struct {
	Temporality int  `json:"aggregationTemporality"`
	Monotonic   bool `json:"isMonotonic"`
	DataPoints  []struct {
		Attributes otlpAttributes `json:"attributes"`
		Start      string         `json:"startTimeUnixNano"`
		Time       string         `json:"timeUnixNano"`
		AsDouble   float64        `json:"asDouble"`
		Sum        float64        `json:"sum"`
		Count      uint64         `json:"count"`
		Counts     []uint64       `json:"bucketCounts"`
	} `json:"dataPoints"`
}

func unixNano(text string) time.Time {
	n, err := strconv.ParseInt(text, 10, 64)
	if err != nil {
		return time.Time{}
	}
	return time.Unix(0, n)
}

// ParsePoints reads a /v1/metrics body. A malformed body becomes a panic: only the tests call it.
func ParsePoints(body string) []Point {
	var doc struct {
		ResourceMetrics []struct {
			Resource struct {
				Attributes otlpAttributes `json:"attributes"`
			} `json:"resource"`
			ScopeMetrics []struct {
				Metrics []struct {
					Name      string    `json:"name"`
					Unit      string    `json:"unit"`
					Gauge     *otlpData `json:"gauge"`
					Sum       *otlpData `json:"sum"`
					Histogram *otlpData `json:"histogram"`
				} `json:"metrics"`
			} `json:"scopeMetrics"`
		} `json:"resourceMetrics"`
	}
	if err := json.Unmarshal([]byte(body), &doc); err != nil {
		panic(err)
	}
	var out []Point
	for _, rm := range doc.ResourceMetrics {
		for _, sm := range rm.ScopeMetrics {
			for _, m := range sm.Metrics {
				kind, data := "gauge", m.Gauge
				if m.Sum != nil {
					kind, data = "sum", m.Sum
				}
				if m.Histogram != nil {
					kind, data = "histogram", m.Histogram
				}
				for _, p := range data.DataPoints {
					out = append(out, Point{
						Name: m.Name, Kind: kind, Unit: m.Unit, Temporality: data.Temporality, Monotonic: data.Monotonic,
						Labels: p.Attributes.read(), Resource: rm.Resource.Attributes.read(),
						Value: p.AsDouble + p.Sum, Count: p.Count, Counts: p.Counts, Start: unixNano(p.Start), Time: unixNano(p.Time),
					})
				}
			}
		}
	}
	return out
}

// Points are the points of the metrics that arrived.
func (s *Server) Points() []Point {
	var out []Point
	for _, b := range s.Bodies("/v1/metrics") {
		out = append(out, ParsePoints(b)...)
	}
	return out
}

// Duration is the name of the request metric.
const Duration = "http.server.request.duration"

// Requests are the durations of the requests that arrived, each series as "METHOD route status xN" (with - for
// what did not come), sorted.
func (s *Server) Requests() []string {
	orDash := func(v string) string {
		if v == "" {
			return "-"
		}
		return v
	}
	out := []string{}
	for _, p := range s.Points() {
		if p.Name == Duration {
			l := p.Labels
			out = append(out, fmt.Sprintf("%s %s %s x%d", l["http.request.method"], orDash(l["http.route"]), orDash(l["http.response.status_code"]), p.Count))
		}
	}
	slices.Sort(out)
	return out
}
