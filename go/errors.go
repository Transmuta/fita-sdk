package fita

// The error in Sentry's format, which Fita's ingestion reads (POST /api/<n>/envelope/).
//
// Using their protocol, and not one of our own, is what lets the same server accept Sentry's SDKs and
// Fita's without two entry points.
//
// The chain of causes comes from errors.Unwrap (and from the Unwrap() []error of errors.Join, depth first),
// from the error the app saw down to the deepest cause, and it goes reversed: the deepest cause first, the
// app's error last, with at most 5. The stack (stack.go) goes on the last one.

import (
	"crypto/rand"
	"encoding/hex"
	"reflect"
	"time"
)

// maxCauses is how many errors of the chain go in the event; maxWalk, how many are read from it.
const (
	maxCauses = 5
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

// errorText is the message of the error. Error() is the app's code, and it may panic.
func errorText(err error) (s string) {
	defer func() {
		if recover() != nil {
			s = "<" + typeName(err) + ">"
		}
	}()
	return err.Error()
}

// causes returns the chain as the app sees it: the error first, then its cause, and so on, without
// repeating (an Unwrap cycle does not hang) and with a cap.
func causes(err error) []error {
	var out []error
	seen := map[any]bool{}
	var visit func(e error)
	visit = func(e error) {
		if e == nil || len(out) >= maxWalk || markSeen(seen, e) {
			return
		}
		out = append(out, e)
		switch u := e.(type) {
		case interface{ Unwrap() []error }:
			for _, child := range safeUnwrapMany(u) {
				visit(child)
			}
		case interface{ Unwrap() error }:
			visit(safeUnwrap(u))
		}
	}
	visit(err)
	return out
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
// the app saw, keeping the 5 closest to it. The stack goes on the last one.
func exceptionValues(err error, frames []map[string]any) []map[string]any {
	chain := causes(err)
	if len(chain) > maxCauses {
		chain = chain[:maxCauses]
	}
	out := make([]map[string]any, 0, len(chain))
	for i := len(chain) - 1; i >= 0; i-- {
		value := map[string]any{"type": typeName(chain[i]), "value": errorText(chain[i])}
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
	header, err := dumps(map[string]any{"event_id": event["event_id"], "sent_at": nowISO(time.Now()), "sdk": sdk})
	if err != nil {
		return nil, err
	}
	item, err := dumps(map[string]any{"type": "event", "length": len(body)})
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, len(header)+len(item)+len(body)+3)
	out = append(out, header...)
	out = append(out, '\n')
	out = append(out, item...)
	out = append(out, '\n')
	out = append(out, body...)
	out = append(out, '\n')
	return out, nil
}
