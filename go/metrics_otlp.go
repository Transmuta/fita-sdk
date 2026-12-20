package fita

// The metrics as OTLP in JSON (POST /v1/metrics): the points of a period, grouped by name, and who they belong
// to.

import (
	"slices"
	"strconv"
	"time"
)

// The OTLP types, with only the fields Fita uses.

type otlpAttribute struct {
	Key   string    `json:"key"`
	Value otlpValue `json:"value"`
}

type otlpValue struct {
	StringValue string `json:"stringValue"`
}

type otlpPoint struct {
	Attributes     []otlpAttribute `json:"attributes"`
	Start          string          `json:"startTimeUnixNano,omitempty"`
	Time           string          `json:"timeUnixNano"`
	AsDouble       *float64        `json:"asDouble,omitempty"`
	Count          uint64          `json:"count,omitempty"`
	Sum            *float64        `json:"sum,omitempty"`
	BucketCounts   []uint64        `json:"bucketCounts,omitempty"`
	ExplicitBounds []float64       `json:"explicitBounds,omitempty"`
}

type otlpSeries struct {
	Temporality int         `json:"aggregationTemporality,omitempty"`
	Monotonic   bool        `json:"isMonotonic,omitempty"`
	DataPoints  []otlpPoint `json:"dataPoints"`
}

type otlpMetric struct {
	Name      string      `json:"name"`
	Unit      string      `json:"unit,omitempty"`
	Gauge     *otlpSeries `json:"gauge,omitempty"`
	Sum       *otlpSeries `json:"sum,omitempty"`
	Histogram *otlpSeries `json:"histogram,omitempty"`
}

// deltaTemporality says that the sum is the period's, and not the whole process's.
const deltaTemporality = 1

// otlpMetrics are the points as OTLP in JSON, grouped by name, with the sum as a delta.
func otlpMetrics(points []metricPoint, start, end time.Time) []otlpMetric {
	from, to := strconv.FormatInt(start.UnixNano(), 10), strconv.FormatInt(end.UnixNano(), 10)
	out := []otlpMetric{}
	at := map[string]*otlpSeries{}
	for _, p := range points {
		series := at[p.name]
		if series == nil {
			series = &otlpSeries{}
			m := otlpMetric{Name: p.name, Unit: p.unit}
			switch p.kind {
			case kindHistogram:
				series.Temporality, m.Histogram = deltaTemporality, series
			case kindCounter:
				series.Temporality, series.Monotonic, m.Sum = deltaTemporality, true, series
			default:
				m.Gauge = series
			}
			at[p.name] = series
			out = append(out, m)
		}
		point := otlpPoint{Attributes: otlpAttributes(p.labels), Time: to}
		switch p.kind {
		case kindHistogram:
			point.Start, point.Count, point.Sum, point.BucketCounts, point.ExplicitBounds = from, p.count, &p.value, p.counts, p.bounds
		case kindCounter:
			point.Start, point.AsDouble = from, &p.value
		default:
			point.AsDouble = &p.value
		}
		series.DataPoints = append(series.DataPoints, point)
	}
	return out
}

func otlpAttributes(labels []metricLabel) []otlpAttribute {
	out := make([]otlpAttribute, len(labels))
	for i, l := range labels {
		out[i] = otlpAttribute{l.name, otlpValue{l.value}}
	}
	return out
}

// ----- in the client -----

// where the process is a function that freezes between calls, and each instance has its own machine name
var serverlessVars = []string{"AWS_LAMBDA_FUNCTION_NAME", "VERCEL", "K_SERVICE", "FUNCTIONS_WORKER_RUNTIME", "NETLIFY"}

func serverless() bool {
	return slices.ContainsFunc(serverlessVars, func(name string) bool { return env(name) != "" })
}

// metricsResource says who the metrics belong to: the service, the environment, the version and the machine (in a
// function, without the machine: each instance would be a series).
func metricsResource(cfg *config) []otlpAttribute {
	host := cfg.serverName
	if serverless() {
		host = ""
	}
	labels := []metricLabel{
		{"service.name", cfg.service}, {"deployment.environment.name", cfg.env}, {"service.version", cfg.release}, {"host.name", host},
	}
	return otlpAttributes(slices.DeleteFunc(labels, func(l metricLabel) bool { return l.value == "" }))
}
