package fita

// The SDK's metrics (contract/metrics.json): fita.Metric and the automatic ones add up here, in the process,
// and every minute one point per series goes out, and not one per call.
//
// The sum goes as a delta (what happened in the period), and not as the total since the process started: with
// several processes of the same service on the same machine, their totals would fight over the same series, and
// a short process would die before the second point, which is the one that would give the difference.
//
// The series cap belongs to the process. A label that changes on every request (the order id) would make one
// series per call, which weighs on Fita and on the bill: past the cap, the count adds up in a single series, with
// otel.metric.overflow, and the SDK warns which metric it is.
//
// The path of almost every call is short: the series already exists, and it is found by a key built on the
// stack, with the read lock, without allocating. Only the first call of each combination in the period goes
// through the redaction and the write lock. Closing the period also takes the write lock, and so a call falls
// entirely in one period or the other.
//
// This file has what the app sees and what turns the metrics on. The aggregator is in metrics_series.go, the labels
// in metrics_labels.go, the OTLP in metrics_otlp.go, the client in metrics_client.go, and the process ones in
// runtime.go.
// runtime.go.

import (
	"fmt"
	"strings"
)

// Labels split a metric into series: each combination is one. The value is a text, a number or a bool;
// anything else (nil, list, map, struct) is left out. What changes on every call (the order id, the email)
// cannot be a label.
type Labels = map[string]any

// MetricOption is what Metric takes on top: the type (Gauge, Counter, Histogram) and the unit (Unit).
type MetricOption interface{ metricOption() }

// MetricType is the type of a metric. The one in the first call of each name stands.
type MetricType string

const (
	// Gauge, the default, keeps the last value of the minute, like the size of a queue.
	Gauge MetricType = "gauge"
	// Counter adds up the calls, like the orders placed. It only takes zero and above.
	Counter MetricType = "counter"
	// Histogram counts how the values spread, for the p95 of a duration.
	Histogram MetricType = "histogram"
)

// Unit is the metric's unit, as in OpenTelemetry: "s", "ms", "By" (bytes), "1" (from 0 to 1).
type Unit string

func (MetricType) metricOption() {}
func (Unit) metricOption()       {}

type metricKind uint8

const (
	kindUnknown metricKind = iota
	kindGauge
	kindCounter
	kindHistogram
)

func (k metricKind) name() MetricType {
	switch k {
	case kindCounter:
		return Counter
	case kindHistogram:
		return Histogram
	}
	return Gauge
}

type metricOptions struct {
	kind metricKind
	unit string
}

func readMetricOptions(options []MetricOption) metricOptions {
	var out metricOptions
	for _, o := range options {
		switch x := o.(type) {
		case MetricType:
			switch x {
			case Gauge:
				out.kind = kindGauge
			case Counter:
				out.kind = kindCounter
			case Histogram:
				out.kind = kindHistogram
			}
		case Unit:
			out.unit = string(x)
		}
	}
	return out
}

// metricsMode says what is on: FITA_METRICS wins over the option, and the public key does not send metrics.
// It also returns the warnings about what does not exist.
func metricsMode(option, fromEnv string, publicKey bool) (mode string, problems []string) {
	if publicKey {
		return "off", nil
	}
	for _, value := range []string{fromEnv, option} {
		switch text := strings.ToLower(strings.TrimSpace(value)); text {
		case "":
		case "all", "true":
			return "all", problems
		case "off", "false":
			return "off", problems
		case "app":
			return "app", problems
		default:
			problems = append(problems, fmt.Sprintf("metrics %q does not exist: use all, app (only the ones from fita.Metric) or off.", value))
		}
	}
	return "all", problems
}
