package fita

// The burst cap on logs (contract/burst.json): a loop that logs without stopping spends the plan's GB before anyone
// sees it. The window starts with the first log after the previous one ended. What was dropped is said once, in a log
// of the SDK's own, before the next window's first log or at the flush. Logs at warn and above count in a window of
// their own: a flood of info cannot bury them.

import (
	"fmt"
	"sync"
	"time"
)

const (
	defaultBurstMax    = 10000
	defaultBurstPeriod = 5 * time.Second
)

// burst is the cap of a client. max 0: no cap.
type burst struct {
	max    int
	period time.Duration

	mu        sync.Mutex
	low, high burstWindow
}

type burstWindow struct {
	start          time.Time
	count, dropped int
}

// admit says whether the log written at now goes out, and how many the window before it dropped, to say first.
func (b *burst) admit(now time.Time, high bool) (keep bool, summary int) {
	if b.max <= 0 {
		return true, 0
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	w := &b.low
	if high {
		w = &b.high
	}
	if w.start.IsZero() || now.Sub(w.start) >= b.period {
		summary = w.dropped
		*w = burstWindow{start: now}
	}
	if w.count >= b.max {
		w.dropped++
		return false, summary
	}
	w.count++
	return true, summary
}

// drain is how many were dropped and not said yet; the windows go on, counting drops from zero.
func (b *burst) drain() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := b.low.dropped + b.high.dropped
	b.low.dropped, b.high.dropped = 0, 0
	return n
}

// burstLimits reads the option: each zero field is the default.
func burstLimits(o Burst, warn warnFunc) (int, time.Duration) {
	if o.Disabled {
		return 0, defaultBurstPeriod
	}
	if o.Max < 0 || o.Period < 0 {
		warn("init:burst", fmt.Sprintf("Burst takes numbers from zero up: using %d logs per %s.", defaultBurstMax, defaultBurstPeriod))
		return defaultBurstMax, defaultBurstPeriod
	}
	return positiveOr(o.Max, defaultBurstMax), positiveOr(o.Period, defaultBurstPeriod)
}
