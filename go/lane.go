package fita

// The send queue: it gathers, sends and keeps what did not go out.
//
// It gathers and sends in one go, whichever comes first: 1 s, 500 items or 1 MB. Without a connection, it
// keeps items up to the cap (10 MB on the server) and tries again in 1 s, 2 s, 4 s… up to 5 min. When full, it
// drops the lowest priority first (debug, then info), and errors are the last to go. Each queue sends in a
// goroutine, which does not keep the process open.

import (
	"errors"
	"sync"
	"time"
)

// maxBackoff is the longest wait between two attempts, for the queues and for the flag rules.
const maxBackoff = 5 * time.Minute

// nextBackoff is the wait after one more failure: 1 s, and double on each one.
func nextBackoff(last time.Duration) time.Duration {
	if last == 0 {
		return time.Second
	}
	return min(maxBackoff, last*2)
}

var errClosed = errors.New("queue closed")

type item struct {
	data     []byte
	priority int // 0 debug, 1 info, 2 warning, 3 error
}

// lane is a send queue: logs, errors, events, spans or metrics, each with its own. The batch being sent stays
// in items until it works: if the request fails, nothing is lost or goes out of order.
type lane struct {
	maxItems  int // items in a request
	maxBytes  int // bytes in a request
	maxBuffer int // bytes kept
	interval  time.Duration
	send      func([][]byte) sendResult
	onRefused func(status int, code string)
	onDropped func(n int)

	mu      sync.Mutex
	items   []*item
	bytes   int
	sending bool
	closed  bool
	running bool // the sending goroutine, which is born with the first item
	backoff time.Duration
	wakeAt  time.Time     // until when to wait after a failure
	due     time.Time     // when the batch goes out; zero: nothing scheduled
	wake    chan struct{} // wakes the sending goroutine
	changed chan struct{} // closed (and replaced) on each change, for whoever is waiting
}

func (l *lane) init() {
	l.wake = make(chan struct{}, 1)
	l.changed = make(chan struct{})
}

// broadcast tells whoever is waiting that the queue changed. With mu locked.
func (l *lane) broadcast() {
	close(l.changed)
	l.changed = make(chan struct{})
}

func (l *lane) poke() {
	select {
	case l.wake <- struct{}{}:
	default:
	}
}

// push adds one more item, already in JSON. It never waits: when full, the queue drops right away.
func (l *lane) push(data []byte, priority int) error {
	dropped := 0
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return errClosed
	}
	l.items = append(l.items, &item{data: data, priority: priority})
	l.bytes += len(data)
	if l.bytes > l.maxBuffer {
		dropped = l.shed()
	}
	now := time.Now()
	if len(l.items) >= l.maxItems || l.bytes >= l.maxBytes {
		l.due = now
	} else if l.due.IsZero() {
		l.due = now.Add(l.interval)
	}
	l.ensureRunning()
	l.mu.Unlock()
	l.poke()
	if dropped > 0 && l.onDropped != nil {
		l.onDropped(dropped)
	}
	return nil
}

// shed: when full, the lowest priority goes, from oldest to newest, until the queue is at 90% of the cap.
func (l *lane) shed() int {
	target := l.maxBuffer * 9 / 10
	dropped := 0
	for priority := 0; priority < 4 && l.bytes > target; priority++ {
		keep := l.items[:0:0]
		for _, it := range l.items {
			if l.bytes > target && it.priority == priority {
				l.bytes -= len(it.data)
				dropped++
			} else {
				keep = append(keep, it)
			}
		}
		l.items = keep
	}
	return dropped
}

// ensureRunning gets the sending goroutine up. With mu locked.
func (l *lane) ensureRunning() {
	if !l.running {
		l.running = true
		go l.run()
	}
}

// requestFlush asks for the sending now, without waiting.
func (l *lane) requestFlush() {
	l.mu.Lock()
	if len(l.items) == 0 && !l.sending {
		l.mu.Unlock()
		return
	}
	l.wakeAt = time.Time{}
	l.due = time.Now()
	l.ensureRunning()
	l.mu.Unlock()
	l.poke()
}

// empty says whether there is nothing in the queue or in the middle of a request. With mu locked.
func (l *lane) empty() bool { return len(l.items) == 0 && !l.sending }

// wait waits for the queue to empty until the deadline. true if it emptied.
func (l *lane) wait(deadline time.Time) bool {
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	for expired := false; ; {
		l.mu.Lock()
		done, changed := l.empty(), l.changed
		l.mu.Unlock()
		if done || expired || !time.Now().Before(deadline) {
			return done
		}
		select {
		case <-changed:
		case <-timer.C:
			expired = true
		}
	}
}

// close accepts nothing more and drops what was left: whoever closes already waited for the flush, and the
// goroutine does not keep retrying after Close.
func (l *lane) close() {
	l.mu.Lock()
	l.closed = true
	l.items = nil
	l.bytes = 0
	l.broadcast()
	l.mu.Unlock()
	l.poke()
}

// take is the next batch, without removing it from the queue. With mu locked.
func (l *lane) take() []*item {
	var batch []*item
	size := 0
	for _, it := range l.items {
		if len(batch) >= l.maxItems {
			break
		}
		if len(batch) > 0 && size+len(it.data) > l.maxBytes {
			break
		}
		batch = append(batch, it)
		size += len(it.data)
	}
	return batch
}

// run sends the batches, one at a time, until the queue closes.
func (l *lane) run() {
	timer := time.NewTimer(time.Hour)
	defer timer.Stop()
	for {
		batch := l.next(timer)
		if batch == nil {
			return
		}
		l.deliver(batch)
	}
}

// next waits for the time of the next batch. nil: the queue closed.
func (l *lane) next(timer *time.Timer) []*item {
	l.mu.Lock()
	defer l.mu.Unlock()
	for {
		if len(l.items) == 0 {
			l.due = time.Time{}
			l.broadcast()
			if l.closed {
				l.running = false
				return nil
			}
			l.mu.Unlock()
			<-l.wake
			l.mu.Lock()
			continue
		}
		at := l.due
		if l.wakeAt.After(at) {
			at = l.wakeAt
		}
		delay := time.Until(at)
		if delay <= 0 {
			l.sending = true
			return l.take()
		}
		l.mu.Unlock()
		timer.Reset(delay)
		select {
		case <-l.wake:
		case <-timer.C:
		}
		l.mu.Lock()
	}
}

// deliver sends a batch and updates the queue.
func (l *lane) deliver(batch []*item) {
	data := make([][]byte, len(batch))
	for i, it := range batch {
		data[i] = it.data
	}
	result := l.trySend(data)
	l.mu.Lock()
	l.sending = false
	if result.retry {
		l.postpone(result.retryAfter)
	} else {
		l.discard(batch)
	}
	l.broadcast()
	l.mu.Unlock()
	if !result.ok && !result.retry && l.onRefused != nil {
		defer func() { _ = recover() }()
		l.onRefused(result.status, result.code)
	}
}

// trySend sends, and a defect counts as the network being down: the batch stays for later.
func (l *lane) trySend(data [][]byte) (r sendResult) {
	defer func() {
		if recover() != nil {
			r = tryAgain
		}
	}()
	return l.send(data)
}

// postpone schedules the next attempt: the wait Fita asked for, or the doubling one. With mu locked.
func (l *lane) postpone(asked time.Duration) {
	l.backoff = nextBackoff(l.backoff)
	wait := l.backoff
	if asked > 0 {
		wait = asked
	}
	now := time.Now()
	l.wakeAt = now.Add(wait)
	l.due = now
}

// discard removes from the queue the batch that went, or that Fita rejected. Part of it may already be gone, if the
// queue filled up during the request. With mu locked.
func (l *lane) discard(batch []*item) {
	l.backoff = 0
	l.wakeAt = time.Time{}
	done := make(map[*item]bool, len(batch))
	for _, it := range batch {
		done[it] = true
	}
	keep := l.items[:0:0]
	for _, it := range l.items {
		if done[it] {
			l.bytes -= len(it.data)
		} else {
			keep = append(keep, it)
		}
	}
	l.items = keep
	// the rest goes out now, without waiting for the interval
	l.due = time.Time{}
	if len(l.items) > 0 {
		l.due = time.Now()
	}
}
