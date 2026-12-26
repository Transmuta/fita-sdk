package fita

// The queue on its own, with a fake sender: when the batch goes out, what waits, what is dropped.

import (
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

type sender struct {
	mu      sync.Mutex
	batches [][]string
	at      []time.Time
	results []sendResult
}

func (s *sender) send(items [][]byte) sendResult {
	s.mu.Lock()
	defer s.mu.Unlock()
	batch := make([]string, len(items))
	for i, it := range items {
		batch[i] = string(it)
	}
	s.batches = append(s.batches, batch)
	s.at = append(s.at, time.Now())
	if len(s.results) > 0 {
		r := s.results[0]
		s.results = s.results[1:]
		return r
	}
	return sent
}

func (s *sender) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.batches)
}

type laneOpts struct {
	maxItems, maxBytes, maxBuffer int
	interval                      time.Duration
}

// The warnings go out in the sending goroutine: whoever checks reads them under the same lock that keeps them.
func newLane(s *sender, o laneOpts) (l *lane, refusals, drops func() string) {
	var mu sync.Mutex
	var refused []string
	var dropped []int
	l = &lane{
		maxItems: o.maxItems, maxBytes: o.maxBytes, maxBuffer: o.maxBuffer, interval: o.interval,
		send: s.send,
		onRefused: func(status int, code string) {
			mu.Lock()
			refused = append(refused, fmt.Sprint(status, code))
			mu.Unlock()
		},
		onDropped: func(n int) { mu.Lock(); dropped = append(dropped, n); mu.Unlock() },
	}
	if l.maxItems == 0 {
		l.maxItems = 500
	}
	if l.maxBytes == 0 {
		l.maxBytes = 1 << 20
	}
	if l.maxBuffer == 0 {
		l.maxBuffer = 10 << 20
	}
	l.init()
	refusals = func() string { mu.Lock(); defer mu.Unlock(); return fmt.Sprint(refused) }
	drops = func() string { mu.Lock(); defer mu.Unlock(); return fmt.Sprint(dropped) }
	return l, refusals, drops
}

// flush asks for the sending and waits for the queue to empty, as the client's Flush does with all of them.
func (l *lane) flush(timeout time.Duration) bool {
	l.requestFlush()
	return l.wait(time.Now().Add(timeout))
}

func (l *lane) size() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.items)
}

func TestTheLaneJoinsUpToTheItemLimitAndSendsTheRestLater(t *testing.T) {
	s := &sender{}
	l, _, _ := newLane(s, laneOpts{maxItems: 3, interval: time.Hour})
	l.wakeAt = time.Now().Add(time.Hour) // nothing goes out before the flush, with all five in the queue
	for i := range 5 {
		_ = l.push([]byte(fmt.Sprint(i)), 1)
	}
	if !l.flush(2 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	if fmt.Sprint(s.batches) != "[[0 1 2] [3 4]]" {
		t.Fatalf("batches: %v", s.batches)
	}
}

func TestTheLaneWaitsTheIntervalBeforeSendingLittle(t *testing.T) {
	s := &sender{}
	l, _, _ := newLane(s, laneOpts{interval: 200 * time.Millisecond})
	started := time.Now()
	_ = l.push([]byte("a"), 1)
	time.Sleep(50 * time.Millisecond)
	if s.count() != 0 {
		t.Fatal("sent before the interval")
	}
	l.wait(time.Now().Add(2 * time.Second))
	if s.count() != 1 || s.at[0].Sub(started) < 150*time.Millisecond {
		t.Fatalf("batches: %v", s.batches)
	}
}

func TestTheByteLimitSplitsTheBatch(t *testing.T) {
	s := &sender{}
	l, _, _ := newLane(s, laneOpts{maxBytes: 10, interval: time.Hour})
	_ = l.push([]byte("123456"), 1)
	_ = l.push([]byte("123456"), 1)
	l.flush(2 * time.Second)
	if len(s.batches) != 2 {
		t.Fatalf("batches: %v", s.batches)
	}
}

func TestWithoutConnectionItKeepsAndRetriesWithGrowingWait(t *testing.T) {
	s := &sender{results: []sendResult{tryAgain, tryAgain, sent}}
	l, _, _ := newLane(s, laneOpts{})
	_ = l.push([]byte("a"), 1)
	l.requestFlush()
	if !l.wait(time.Now().Add(6 * time.Second)) {
		t.Fatal("did not send after coming back")
	}
	if len(s.at) != 3 {
		t.Fatalf("attempts: %d", len(s.at))
	}
	first, second := s.at[1].Sub(s.at[0]), s.at[2].Sub(s.at[1])
	if first < 900*time.Millisecond || second < 1900*time.Millisecond {
		t.Fatalf("the backoff did not grow: %v, %v", first, second)
	}
}

func TestTheLaneRespectsRetryAfter(t *testing.T) {
	s := &sender{results: []sendResult{{retry: true, retryAfter: 300 * time.Millisecond}}}
	l, _, _ := newLane(s, laneOpts{})
	_ = l.push([]byte("a"), 1)
	l.requestFlush()
	l.wait(time.Now().Add(3 * time.Second))
	if len(s.at) != 2 || s.at[1].Sub(s.at[0]) < 250*time.Millisecond || s.at[1].Sub(s.at[0]) > 900*time.Millisecond {
		t.Fatalf("attempts: %v", s.at)
	}
}

func TestFlushRetriesRightAwayInsteadOfWaitingTheBackoff(t *testing.T) {
	s := &sender{results: []sendResult{tryAgain}}
	l, _, _ := newLane(s, laneOpts{})
	l.backoff = 2 * time.Minute
	_ = l.push([]byte("a"), 1)
	l.requestFlush()
	for s.count() < 1 {
		time.Sleep(time.Millisecond)
	}
	if !l.flush(time.Second) {
		t.Fatal("the flush waited out the long backoff")
	}
}

func TestARefusalWarnsAndDropsWithoutRepeating(t *testing.T) {
	s := &sender{results: []sendResult{{status: 401, code: "key"}}}
	l, refusals, _ := newLane(s, laneOpts{})
	_ = l.push([]byte("a"), 1)
	if !l.flush(time.Second) {
		t.Fatal("the rejected one stays in the queue")
	}
	time.Sleep(50 * time.Millisecond)
	if s.count() != 1 || refusals() != "[401key]" {
		t.Fatalf("attempts %d, rejections %s", s.count(), refusals())
	}
}

func TestFullDropsTheLowestPriorityFirstAndTheErrorStays(t *testing.T) {
	s := &sender{results: []sendResult{tryAgain}}
	l, _, drops := newLane(s, laneOpts{maxBuffer: 50, interval: time.Hour})
	l.wakeAt = time.Now().Add(time.Hour)
	for i, p := range []int{3, 0, 1, 0, 2, 1} {
		_ = l.push([]byte(fmt.Sprintf("%d-%08d", p, i)), p) // 10 bytes each
	}
	l.mu.Lock()
	var kept []string
	for _, it := range l.items {
		kept = append(kept, string(it.data))
	}
	l.mu.Unlock()
	if strings.Join(kept, ",") != "3-00000000,1-00000002,2-00000004,1-00000005" {
		t.Fatalf("these stayed: %v", kept)
	}
	if drops() != "[2]" {
		t.Fatalf("dropped: %s", drops())
	}
}

func TestFlushGivesUpOnTimeWithoutHanging(t *testing.T) {
	s := &sender{}
	slow := func(items [][]byte) sendResult { time.Sleep(time.Second); return s.send(items) }
	l, _, _ := newLane(s, laneOpts{})
	l.send = slow
	_ = l.push([]byte("a"), 1)
	started := time.Now()
	if l.flush(100 * time.Millisecond) {
		t.Fatal("said that it sent")
	}
	if time.Since(started) > 500*time.Millisecond {
		t.Fatal("the flush went past the timeout")
	}
}

func TestAfterClosingItTakesNothingMore(t *testing.T) {
	s := &sender{}
	l, _, _ := newLane(s, laneOpts{})
	l.close()
	if err := l.push([]byte("a"), 1); err == nil || l.size() != 0 {
		t.Fatal("accepted after being closed")
	}
}

func TestASendThatBreaksKeepsTheItemsForLater(t *testing.T) {
	s := &sender{}
	l, _, _ := newLane(s, laneOpts{interval: time.Hour})
	broken := true
	l.send = func(items [][]byte) sendResult {
		if broken {
			broken = false
			panic("it broke")
		}
		return s.send(items)
	}
	_ = l.push([]byte("a"), 1)
	if l.flush(100 * time.Millisecond) {
		t.Fatal("said that it sent")
	}
	if !l.flush(2*time.Second) || fmt.Sprint(s.batches) != "[[a]]" {
		t.Fatalf("the item was lost: %v", s.batches)
	}
}

func TestAWarningThatBreaksDoesNotStopTheLane(t *testing.T) {
	s := &sender{results: []sendResult{{status: 400}}}
	l, _, _ := newLane(s, laneOpts{})
	l.onRefused = func(int, string) { panic("it broke") }
	_ = l.push([]byte("a"), 1)
	l.flush(time.Second)
	_ = l.push([]byte("b"), 1)
	if !l.flush(time.Second) || s.count() != 2 {
		t.Fatalf("the queue stopped: %v", s.batches)
	}
}

// A batch that the full queue dropped while it was being sent cannot be subtracted from the size twice.
func TestWhatIsDroppedDuringTheSendIsNotCountedTwice(t *testing.T) {
	s := &sender{}
	sending, answer := make(chan struct{}), make(chan struct{})
	l, _, _ := newLane(s, laneOpts{maxItems: 1, maxBuffer: 25})
	l.send = func(items [][]byte) sendResult {
		sending <- struct{}{}
		<-answer
		return s.send(items)
	}
	_ = l.push([]byte("0123456789"), 0)
	<-sending
	_ = l.push([]byte("abcdefghij"), 3)
	_ = l.push([]byte("ABCDEFGHIJ"), 3) // past the cap: what is being sent goes away
	answer <- struct{}{}
	for range 2 {
		<-sending
		answer <- struct{}{}
	}
	if !l.wait(time.Now().Add(time.Second)) || l.bytes != 0 || s.count() != 3 {
		t.Fatalf("%d bytes left over, and these went: %v", l.bytes, s.batches)
	}
}

// With several requests at once, a failure is one failure: the wait grows once, and a single request asks whether Fita
// is back.
func TestInParallelAFailureCountsOnceAndASingleRequestProbes(t *testing.T) {
	var mu sync.Mutex
	flying, most, calls := 0, 0, 0
	down := true
	l, _, _ := newLane(&sender{}, laneOpts{maxItems: 1})
	l.parallel = 5
	l.send = func([][]byte) sendResult {
		mu.Lock()
		flying++
		calls++
		most = max(most, flying)
		failing := down
		mu.Unlock()
		time.Sleep(50 * time.Millisecond)
		mu.Lock()
		defer mu.Unlock()
		flying--
		if failing {
			return tryAgain
		}
		return sent
	}
	for range 12 {
		_ = l.push([]byte("a"), 3)
	}
	time.Sleep(300 * time.Millisecond)
	l.mu.Lock()
	if calls != 5 || most != 5 || l.backoff != time.Second || l.flying != 0 || len(l.items) != 12 {
		t.Fatalf("%d calls, %d at once, waiting %s, %d in the queue", calls, most, l.backoff, len(l.items))
	}
	l.mu.Unlock()
	most = 0
	l.requestFlush() // still down: the probe goes alone
	time.Sleep(200 * time.Millisecond)
	mu.Lock()
	if calls != 6 || most != 1 {
		t.Fatalf("%d calls, %d at once", calls, most)
	}
	down = false
	mu.Unlock()
	if !l.flush(3*time.Second) || calls != 18 || most != 5 {
		t.Fatalf("after coming back: %d calls, %d at once", calls, most)
	}
}
