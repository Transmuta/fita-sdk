package fita

// The metrics in the client: the clock that closes the period, the sending and the app's call.

import (
	"fmt"
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

const (
	metricsInterval = time.Minute
	// how many points go in one queue item
	pointsPerItem = 500
)

// meter is the state of a client's metrics.
type meter struct {
	aggregator atomic.Pointer[aggregator] // nil: off
	every      time.Duration              // the interval, which only the tests change

	mu       sync.Mutex // closes one period at a time
	since    time.Time  // when the current period started
	runtime  *runtimeMetrics
	lastRead atomic.Bool // the process numbers were already read for the last time
}

// startMetrics starts the aggregator and its clock. Called by Init, with the configuration ready.
func (c *Client) startMetrics(cfg *config, option string) {
	mode, problems := metricsMode(option, env("FITA_METRICS"), cfg.key.Kind == "public")
	for i, p := range problems {
		c.warn(fmt.Sprintf("init:metrics:%d", i), p)
	}
	if mode == "off" {
		return
	}
	a := newAggregator(cfg.policy, c.warn, defaultMetricLimits)
	a.requests = mode == "all"
	// in a function, the process freezes between calls, and its numbers say nothing
	if mode == "all" && !serverless() {
		c.metrics.runtime = newRuntimeMetrics()
	}
	c.metrics.since = time.Now()
	c.metrics.aggregator.Store(a)
	go c.tickMetrics(positiveOr(c.metrics.every, metricsInterval))
}

// tickMetrics closes a period on each interval, until Close.
func (c *Client) tickMetrics(every time.Duration) {
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-c.stop:
			return
		case <-ticker.C:
			c.sendMetrics(true)
		}
	}
}

// sendMetrics closes the period: one point per series, in items of up to 500. With readRuntime, it also reads
// the process numbers.
func (c *Client) sendMetrics(readRuntime bool) {
	defer c.guard("metrics")
	a, cfg := c.metrics.aggregator.Load(), c.cfg.Load()
	if a == nil || cfg == nil || c.closed.Load() {
		return
	}
	c.metrics.mu.Lock()
	defer c.metrics.mu.Unlock()
	if readRuntime && c.metrics.runtime != nil {
		c.metrics.runtime.read(a)
	}
	points := a.drain()
	start, end := c.metrics.since, time.Now()
	c.metrics.since = end
	if len(points) == 0 {
		return
	}
	if cfg.dryRun {
		c.print(fmt.Sprintf("(development, not sent) %d metrics", len(points)))
		return
	}
	for chunk := range slices.Chunk(points, pointsPerItem) {
		item, err := dumps(map[string]any{
			"resource": map[string]any{"attributes": metricsResource(cfg)},
			"scopeMetrics": []any{map[string]any{
				"scope": sdkInfo, "metrics": otlpMetrics(chunk, start, end),
			}},
		})
		if err != nil {
			c.warn("encode:metrics", fmt.Sprintf("could not write the metrics as JSON: %v", err))
			continue
		}
		_ = c.lanes["metrics"].push(item, 1)
	}
}

// lastMetrics is the sending at the end of the process: it reads its numbers for the last time, only once.
func (c *Client) lastMetrics() {
	c.sendMetrics(!c.metrics.lastRead.Swap(true))
}

// Metric adds up one of the app's numbers: the size of a queue, the orders placed, how long the charge took.
//
//	fita.Metric("queue.emails", float64(len(queue)), nil)                 // the last value of the minute
//	fita.Metric("orders", 1, fita.Labels{"gateway": "pix"}, fita.Counter) // the sum of the calls
//	fita.Metric("charge.duration", 0.84, nil, fita.Histogram, fita.Unit("s"))
//
// It adds up in the process and goes out every minute, one point per combination of labels: calling it on every
// request is cheap, but what changes on each one (the order id) cannot be a label.
func (c *Client) Metric(name string, value float64, labels Labels, options ...MetricOption) {
	if c == nil {
		return
	}
	c.early("fita.Metric")
	a := c.metrics.aggregator.Load()
	if a == nil {
		return
	}
	defer c.guard("Metric")
	a.record(name, value, labels, readMetricOptions(options), 1)
}

// measuresRequests says whether the request duration is on.
func (c *Client) measuresRequests() bool {
	a := c.metrics.aggregator.Load()
	return a != nil && a.requests
}

// recordRequest adds up the duration of a request.
func (c *Client) recordRequest(method, route string, status int, took time.Duration) {
	a := c.metrics.aggregator.Load()
	if a == nil || !a.requests {
		return
	}
	defer c.guard("request")
	a.recordRequest(method, route, status, took.Seconds())
}
