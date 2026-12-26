package fita

// The client: it starts (Init), waits for the sending (Flush) and stops (Close). Each thing it does lives in
// its own file: the configuration (config.go), the warnings (console.go), the way to the queue (enqueue.go), the
// logs (logs.go), the errors (capture.go), Analytics (analytics.go), the flags (flags_client.go), the metrics
// (metrics_client.go) and the link with the traces (traces.go).

import (
	"context"
	"fmt"
	"io"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"fita.sh/go/internal/bridge"
)

// exitWait is how long the SDK holds a process that is ending when the app gave no timeout.
const exitWait = 2 * time.Second

// Client is a Fita client. The package functions (fita.Init, fita.Info...) share a single one, and almost
// no app needs another; New creates a separate one. Every method of a nil *Client does nothing.
type Client struct {
	console

	initMu   sync.Mutex
	cfg      atomic.Pointer[config] // nil: off
	closed   atomic.Bool
	lanes    map[string]*lane // written in Init, before cfg: whoever saw cfg reads it without a lock
	sink     *clientSink
	cleanups []func()      // what Close undoes, from last to first
	stop     chan struct{} // closed in Close: for the client's goroutines

	rules     *flagRules
	cohorts   cohortAnswers
	exposures exposures

	metrics meter

	burst      *burst        // written in Init, before cfg
	flagsEvery time.Duration // the interval of the rules, which only the tests change

	inBeforeSend atomic.Int32
	// Init ran, even if it left the SDK off: from there on, silence is what the app chose or was warned about
	asked    atomic.Bool
	lastWait failedWait
}

func newClient() *Client {
	return &Client{rules: newFlagRules(), stop: make(chan struct{})}
}

// New creates a separate client, already started with the options. The usual way is fita.Init.
func New(o Options) *Client {
	c := newClient()
	c.Init(o)
	return c
}

// Format writes the client into one of the app's logs or panics: only whose it is. Without it, fmt would walk the
// whole client, with the maps other goroutines are writing, and Go kills the process when that happens.
func (c *Client) Format(s fmt.State, _ rune) {
	var cfg *config
	if c != nil {
		cfg = c.cfg.Load()
	}
	if cfg == nil {
		_, _ = io.WriteString(s, "fita.Client(off)")
		return
	}
	fmt.Fprintf(s, "fita.Client(%s, %s)", cfg.service, cfg.env)
}

func orBackground(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}

// Init starts the client. Calling it again changes nothing: the first configuration stands.
func (c *Client) Init(o Options) {
	if c == nil {
		return
	}
	defer c.guard("Init")
	c.initMu.Lock()
	defer c.initMu.Unlock()
	c.asked.Store(true)
	if c.cfg.Load() != nil || c.closed.Load() {
		c.warn("init:twice", "fita.Init was called again; the first configuration stands.")
		return
	}
	if o.Disabled || strings.EqualFold(env("FITA_ENABLED"), "false") {
		return
	}
	cfg := newConfig(o, c.warn)
	if cfg == nil {
		return
	}
	cfg.flagsInterval = positiveOr(c.flagsEvery, cfg.flagsInterval)
	c.secret.Store(&cfg.key)
	c.burst = &burst{max: cfg.burstMax, period: cfg.burstPeriod}
	c.lanes = newLanes(cfg, c.warn)
	c.sink = &clientSink{c: c, cfg: cfg}
	bridge.SetSink(c.sink)
	c.cfg.Store(cfg)
	c.startMetrics(cfg, o.Metrics)
	if o.HandleSIGTERM {
		c.hookSIGTERM()
	}
	if !cfg.dryRun {
		go c.pollRules()
	}
}

// early warns once that a call came before Init, and that what it gave Fita is lost.
func (c *Client) early(what string) {
	if c.asked.Load() || c.asked.Swap(true) || strings.EqualFold(env("FITA_ENABLED"), "false") {
		return
	}
	c.warn("early", what+" was used before fita.Init: until it runs, nothing is sent and the flags answer the fallback. Call fita.Init first, when the app starts.")
}

// Flush sends what is in the queue and waits for up to timeout. It returns true if everything was sent.
func (c *Client) Flush(timeout time.Duration) (done bool) { return c.flush(timeout, false) }

// flush is Flush. last: the process is ending, and its numbers go one last time.
func (c *Client) flush(timeout time.Duration, last bool) (done bool) {
	if c == nil || c.cfg.Load() == nil {
		return true
	}
	defer c.guard("Flush")
	return c.flushAll(timeout, last)
}

// flushAll sends everything and waits. The app's Flush (last false) does not read the process numbers: in a
// function that calls it on every request, they would go out on each one.
func (c *Client) flushAll(timeout time.Duration, last bool) bool {
	started := time.Now()
	deadline := started.Add(max(0, timeout))
	if last {
		deadline = deadline.Add(-c.lastWait.recent())
		c.lastMetrics()
	} else {
		c.sendMetrics(false)
	}
	// the spans that were waiting for fita.Init go into the queue first
	traced(func(t bridge.Tracing) { t.Flush() })
	c.sayDropped(c.burst.drain())
	// all of them start sending before we wait for the first one: there is a single timeout, for all of them
	for _, l := range c.lanes {
		l.requestFlush()
	}
	ok := true
	for _, l := range c.lanes {
		if !l.wait(deadline) {
			ok = false
		}
	}
	if !ok {
		c.lastWait.remember(time.Since(started))
	}
	return ok
}

// Close runs Flush and stops the SDK: after it nothing else goes out, and the flags keep the last rules.
func (c *Client) Close(timeout time.Duration) (done bool) {
	if c == nil {
		return true
	}
	defer c.guard("Close")
	c.initMu.Lock()
	defer c.initMu.Unlock()
	if c.closed.Load() {
		return true
	}
	done = c.flush(timeout, true)
	c.closed.Store(true)
	c.metrics.aggregator.Store(nil)
	for _, l := range c.lanes {
		l.close()
	}
	close(c.stop)
	for i := len(c.cleanups) - 1; i >= 0; i-- {
		func() {
			defer func() { _ = recover() }()
			c.cleanups[i]()
		}()
	}
	c.cleanups = nil
	if c.sink != nil {
		bridge.DropSink(c.sink)
	}
	c.cfg.Store(nil)
	return done
}

// failedWait remembers the last flush that did not finish: the end of the process does not wait again. With Fita
// not answering, defer fita.Recover and defer fita.Close, one after the other, held the app for 4 s.
type failedWait struct {
	mu   sync.Mutex
	at   time.Time
	took time.Duration
}

func (w *failedWait) remember(took time.Duration) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.at, w.took = time.Now(), took
}

// recent is how long the flush that just failed waited, or zero if there was none a moment ago.
func (w *failedWait) recent() time.Duration {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.at.IsZero() || time.Since(w.at) > time.Second {
		return 0
	}
	return w.took
}
