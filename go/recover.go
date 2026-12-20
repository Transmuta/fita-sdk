package fita

// fita.Recover: it sends the panic that is taking the process down and lets it go on.

import (
	"context"
	"reflect"
	"runtime"
	"strconv"
	"sync"
	"time"
)

// Recover sends the panic that is taking the goroutine down, waits up to 2 s for the sending and panics
// again with the same value, so that the process ends as it would without the SDK (Go exits with 2 and
// writes the stack to stderr). It goes in a defer, in main and at the start of each goroutine:
//
//	defer fita.Recover()
//
// An HTTP handler's panic belongs to fitahttp.Handler, which returns 500 and keeps the server up.
func Recover() { std.recoverAndRepanic(recover()) }

// Recover of the client: the same as fita.Recover.
func (c *Client) Recover() { c.recoverAndRepanic(recover()) }

func (c *Client) recoverAndRepanic(v any) {
	if v == nil {
		return
	}
	if c != nil {
		c.capturePanic(context.Background(), v, "panic")
		c.flush(exitWait, true)
	}
	rememberRepanic(v)
	panic(v)
}

// fita.Recover sends the panic and throws the same value again. If one of Fita's middlewares is around it (Recover
// inside a handler), it sees the same panic right after, in the same goroutine, and does not send it again. The
// goroutine is the key: the same panic text in another request is another error.
//
// A panic that no middleware saw (one from a goroutine that the app recovered on its own) is left behind: past
// maxRepanics, the ones older than repanicTTL go.
const (
	repanicTTL  = 5 * time.Second
	maxRepanics = 1000
)

var (
	repanicMu sync.Mutex
	repanics  = map[uint64]repanic{}
)

type repanic struct {
	value any
	at    time.Time
}

// goroutineID is the goroutine's number, which Go only tells in the text of the stack.
func goroutineID() uint64 {
	var buf [64]byte
	n := runtime.Stack(buf[:], false)
	// "goroutine 123 [running]:"
	const head = len("goroutine ")
	if n <= head {
		return 0
	}
	end := head
	for end < n && buf[end] >= '0' && buf[end] <= '9' {
		end++
	}
	id, _ := strconv.ParseUint(string(buf[head:end]), 10, 64)
	return id
}

// rememberRepanic keeps the panic that is about to be thrown again.
func rememberRepanic(v any) {
	id := goroutineID()
	repanicMu.Lock()
	defer repanicMu.Unlock()
	now := time.Now()
	if len(repanics) > maxRepanics {
		for k, r := range repanics {
			if now.Sub(r.at) > repanicTTL {
				delete(repanics, k)
			}
		}
	}
	repanics[id] = repanic{value: v, at: now}
}

// repanicked says (and forgets) whether v is the panic that fita.Recover just threw again in this
// goroutine.
func repanicked(v any) bool {
	repanicMu.Lock()
	defer repanicMu.Unlock()
	if len(repanics) == 0 {
		return false
	}
	id := goroutineID()
	r, ok := repanics[id]
	if !ok {
		return false
	}
	delete(repanics, id)
	return time.Since(r.at) < repanicTTL && sameValue(r.value, v)
}

// sameValue compares two panic values. == panics with a map, a list or a struct that holds one of them, and then
// what is inside is what counts.
func sameValue(a, b any) bool {
	if reflect.ValueOf(a).Comparable() && reflect.ValueOf(b).Comparable() {
		return a == b
	}
	return reflect.DeepEqual(a, b)
}
