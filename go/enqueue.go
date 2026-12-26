package fita

// The way of an item to the queue: the app's BeforeSend, the redaction, the JSON and the queue of its product. The
// metrics and the traces arrive redacted and ready, and go straight into the queue.

import (
	"fmt"
	"time"
)

// maxNestedBeforeSend cuts off a BeforeSend that calls fita itself, which would become an endless recursion.
const maxNestedBeforeSend = 10000

var (
	userAgent = "fita-sh-go/" + Version
	sdkInfo   = map[string]string{"name": "fita-sh.go", "version": Version}
)

// enqueue redacts an item and puts it in the queue. kind is what BeforeSend receives: log, error or event. toBytes
// writes the item once it is redacted.
func (c *Client) enqueue(laneName, kind string, data map[string]any, priority int, toBytes func(map[string]any) ([]byte, error)) {
	cfg := c.cfg.Load()
	if cfg == nil || c.closed.Load() {
		return
	}
	ready, ok := c.prepare(cfg, kind, data)
	if !ok {
		return
	}
	if cfg.dryRun {
		text, _ := dumps(ready)
		c.print(fmt.Sprintf("(development, not sent) %s %s", kind, text))
		return
	}
	payload, err := toBytes(ready)
	if err != nil {
		c.warn("encode:"+kind, fmt.Sprintf("could not write the %s as JSON: %v", kind, err))
		return
	}
	_ = c.lanes[laneName].push(payload, priority)
}

// itemJSON is the toBytes of an item that goes as it is.
func itemJSON(item map[string]any) ([]byte, error) { return dumps(item) }

// prepare passes the item through BeforeSend and the redaction, in this order: not even the app's code can send a
// password by accident. false: the app does not want it to go.
func (c *Client) prepare(cfg *config, kind string, data map[string]any) (map[string]any, bool) {
	if cfg.beforeSend != nil {
		if data = c.callBeforeSend(cfg, kind, data); data == nil {
			return nil, false
		}
	}
	clean, ok := redactItem(kind, data, cfg.policy).(map[string]any)
	return clean, ok
}

func (c *Client) callBeforeSend(cfg *config, kind string, data map[string]any) (out map[string]any) {
	defer c.inBeforeSend.Add(-1)
	if c.inBeforeSend.Add(1) > maxNestedBeforeSend {
		return nil
	}
	defer func() {
		if r := recover(); r != nil {
			c.warn("before_send", fmt.Sprintf("BeforeSend panicked, and the item was sent without it: %v", r))
			out = data
		}
	}()
	return cfg.beforeSend(kind, data)
}

// errorsAtOnce is how many errors are in the middle of a request at once.
const errorsAtOnce = 20

// newLanes builds the queues, one per product: one that fills up or is rejected does not hold the others.
func newLanes(cfg *config, warn warnFunc) map[string]*lane {
	bearer := map[string]string{
		"authorization": cfg.key.bearer(),
		"content-type":  "application/json",
		"user-agent":    userAgent,
	}
	sentry := map[string]string{
		"content-type":  "application/x-sentry-envelope",
		"x-sentry-auth": "Sentry sentry_version=7, sentry_key=" + cfg.key.reveal() + ", sentry_client=" + userAgent,
		"user-agent":    userAgent,
	}
	post := func(path string, headers map[string]string, wrap func([][]byte) []byte) func([][]byte) sendResult {
		return func(items [][]byte) sendResult { return httpSend(cfg.host+path, headers, wrap(items)) }
	}
	build := func(what string, maxItems, maxBuffer int, interval time.Duration, send func([][]byte) sendResult) *lane {
		l := &lane{
			maxItems: maxItems, maxBytes: cfg.batch.MaxBytes, maxBuffer: maxBuffer, interval: interval,
			send: send, onRefused: warnRefused(warn, what), onDropped: warnDropped(warn, what),
		}
		l.init()
		return l
	}
	b, small := cfg.batch, cfg.buffer/4
	lanes := map[string]*lane{
		"logs": build("logs", b.MaxItems, cfg.buffer, b.Interval, post("/v1/logs", bearer, joined("[", "]"))),
		// an error goes alone and right away: Sentry's envelope carries a single event
		"errors": build("errors", 1, small, 0, post("/api/1/envelope/", sentry, func(items [][]byte) []byte { return items[0] })),
		"events": build("events", b.MaxItems, small, b.Interval, post("/v1/events", bearer, joined("[", "]"))),
		// an item here is a resourceSpans with up to 100 spans
		"traces": build("traces", min(b.MaxItems, 100), small, b.Interval, post("/v1/traces", bearer, joined(`{"resourceSpans":[`, "]}"))),
		// and here, a resourceMetrics with up to 500 points
		"metrics": build("metrics", min(b.MaxItems, 20), small, b.Interval, post("/v1/metrics", bearer, joined(`{"resourceMetrics":[`, "]}"))),
	}
	lanes["errors"].parallel = errorsAtOnce
	return lanes
}

// joined puts the items, already in JSON, in a list between before and after.
func joined(before, after string) func([][]byte) []byte {
	return func(items [][]byte) []byte {
		size := len(before) + len(after) + len(items)
		for _, it := range items {
			size += len(it)
		}
		out := make([]byte, 0, size)
		out = append(out, before...)
		for i, it := range items {
			if i > 0 {
				out = append(out, ',')
			}
			out = append(out, it...)
		}
		return append(out, after...)
	}
}

func warnDropped(warn warnFunc, what string) func(int) {
	return func(n int) {
		warn("dropped:"+what, fmt.Sprintf("the %s queue is full (is Fita not answering?): %d items dropped, the lowest levels first.", what, n))
	}
}
