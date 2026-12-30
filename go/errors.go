package fita

// The error in Sentry's format, which Fita's ingestion reads (POST /api/<n>/envelope/).
//
// Using their protocol, and not one of our own, is what lets the same server accept Sentry's SDKs and
// Fita's without two entry points.
//
// The chain of causes comes from errors.Unwrap (and from the Unwrap() []error of errors.Join, depth first),
// from the error the app saw down to the deepest cause, and it goes reversed: the deepest cause first, the
// app's error last. At most 5 causes deep, and 10 errors with the ones a group gathers. The stack (stack.go) goes on
// the last one.

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"time"
)

// maxCauses is how many errors of a chain go in the event, and maxValues, how many with those of a group; maxWalk, how
// many are read to know whether the error already went.
const (
	maxCauses = 5
	maxValues = 10
	maxWalk   = 64
)

// baseType is the type of the error without the pointer.
func baseType(v any) reflect.Type {
	t := reflect.TypeOf(v)
	for t.Kind() == reflect.Pointer && t.Name() == "" {
		t = t.Elem()
	}
	return t
}

// typeName is the name of the error's type, without the package and without the pointer (GatewayError,
// wrapError), like Sentry's type; the package goes separately, in module.
func typeName(v any) string {
	t := baseType(v)
	if t.Name() == "" {
		return t.String()
	}
	return t.Name()
}

// errorText is the message of the error, without a row's values (rows.go). Error() is the app's code, and it may panic.
func (p *policy) errorText(err error) (s string) {
	defer func() {
		if recover() != nil {
			s = "<" + typeName(err) + ">"
		}
	}()
	return p.withoutRows(err.Error())
}

// causes returns the chain as the app sees it: the error first, then its cause, and so on, without
// repeating (an Unwrap cycle does not hang) and with a cap.
func causes(err error) []error { return walkCauses(err, maxWalk, maxWalk) }

// walkCauses is causes with its caps: how deep each chain goes, and how many errors in total.
func walkCauses(err error, deep, total int) []error {
	var out []error
	seen := map[any]bool{}
	var visit func(e error, depth int)
	visit = func(e error, depth int) {
		if e == nil || depth >= deep || len(out) >= total || markSeen(seen, e) {
			return
		}
		out = append(out, e)
		inside, cause := unwrapped(e)
		for _, child := range inside {
			visit(child, depth) // an error of a group is beside it, and not below it
		}
		visit(cause, depth+1)
	}
	visit(err, 0)
	return out
}

// unwrapped is what is inside an error: its cause, or the errors it gathers (errors.Join, a fmt.Errorf with two %w).
func unwrapped(e error) (inside []error, cause error) {
	switch u := e.(type) {
	case interface{ Unwrap() []error }:
		return safeUnwrapMany(u), nil
	case interface{ Unwrap() error }:
		return nil, safeUnwrap(u)
	}
	return nil, nil
}

// exceptionText is the message Fita shows: a group without one takes those of the errors inside.
func (p *policy) exceptionText(err error) string {
	text := p.errorText(err)
	if text != "" {
		return withoutDetails(text, err)
	}
	inside, _ := unwrapped(err)
	var messages []string
	for _, e := range inside {
		if e == nil {
			continue
		}
		if m := withoutDetails(p.errorText(e), e); m != "" && !slices.Contains(messages, m) && len(messages) < 3 {
			messages = append(messages, m)
		}
	}
	return strings.Join(messages, "; ")
}

// markSeen stores the error and says whether it had already gone by. One that cannot be a map key is not stored,
// and the maxWalk cap stops a cycle of them.
func markSeen(seen map[any]bool, e error) (was bool) {
	if !comparableError(e) {
		return false
	}
	was = seen[e]
	seen[e] = true
	return was
}

// safeUnwrap and safeUnwrapMany call Unwrap, which is also the app's code: one that panics counts as an error
// with no cause.
func safeUnwrap(u interface{ Unwrap() error }) (e error) {
	defer func() {
		if recover() != nil {
			e = nil
		}
	}()
	return u.Unwrap()
}

func safeUnwrapMany(u interface{ Unwrap() []error }) (e []error) {
	defer func() {
		if recover() != nil {
			e = nil
		}
	}()
	return u.Unwrap()
}

// exceptionValues is the chain in Sentry's exception.values format: from the deepest cause to the error
// the app saw, keeping the ones closest to it. The stack goes on the last one.
func (p *policy) exceptionValues(err error, frames []map[string]any) []map[string]any {
	chain := walkCauses(err, maxCauses, maxValues)
	out := make([]map[string]any, 0, len(chain))
	for i := len(chain) - 1; i >= 0; i-- {
		value := map[string]any{"type": typeName(chain[i]), "value": p.exceptionText(chain[i])}
		if mod := baseType(chain[i]).PkgPath(); mod != "" {
			value["module"] = mod
		}
		out = append(out, value)
	}
	if len(out) > 0 && len(frames) > 0 {
		out[len(out)-1]["stacktrace"] = map[string]any{"frames": frames}
	}
	return out
}

// eventID is an event id: 32 hexadecimal digits, as Sentry asks.
func eventID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return hex.EncodeToString(b[:])
}

// envelope is Sentry's envelope with one event: header, item header and the event, one per line. The
// length is the number of bytes of the event in UTF-8.
func envelope(event map[string]any, sdk map[string]string) ([]byte, error) {
	body, err := dumps(event)
	if err != nil {
		return nil, err
	}
	return jsonLines(
		map[string]any{"event_id": event["event_id"], "sent_at": nowISO(time.Now()), "sdk": sdk},
		map[string]any{"type": "event", "length": len(body)},
		json.RawMessage(body),
	)
}

// jsonLines writes each value as JSON, one per line.
func jsonLines(values ...any) ([]byte, error) {
	var out []byte
	for _, v := range values {
		line, err := dumps(v)
		if err != nil {
			return nil, err
		}
		out = append(append(out, line...), '\n')
	}
	return out, nil
}
