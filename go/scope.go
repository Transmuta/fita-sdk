package fita

// The user and the flags of a request, which travel in the context.Context.

import (
	"context"
	"maps"
	"reflect"
	"sync"

	"fita.sh/go/internal/bridge"
)

// scopeKey keeps the user in the context.Context: Go's way of saying "whatever runs with this ctx belongs to
// the user id".
type scopeKey struct{}

// scope is the user of a WithUser and the variant of each flag they read. The pieces of a request may run
// in different goroutines with the same ctx: everything here goes through the lock.
//
// fitahttp (and fitagin, fitaecho) puts a request scope, still without a user, in the ctx of each request (request.go).
// A WithUser inside it creates a user scope linked to it (parent): the variant that was read and the user
// go up to the request's, and the error the middleware sends at the end carries both. The request's scope
// is also the one that remembers what was already sent, so that the same error does not go twice (the
// handler's CaptureError and the middleware that sees the same error come back).
//
// A nil *scope is the one of a ctx with no user and no request: every method of it works, and does nothing.
type scope struct {
	mu     sync.Mutex
	id     string
	traits Traits
	flags  map[string]string
	parent *scope

	// only in the top scope (the request's, or that of a WithUser outside one)
	sent     map[any]string
	panicked bool
}

// The caps of a scope, so that a long request does not grow in memory: the nested WithUsers that are walked, the
// variants and the errors it remembers.
const (
	maxNested   = 64
	maxVariants = 200
	maxSent     = 64
)

func newScope(id string) *scope {
	return &scope{id: id, flags: map[string]string{}}
}

// scopeFrom is the scope of ctx, or nil.
func scopeFrom(ctx context.Context) *scope {
	if ctx == nil {
		return nil
	}
	s, _ := ctx.Value(scopeKey{}).(*scope)
	return s
}

// separate is the scope of a request inside a server whose own ctx may already have a user: it starts with that user,
// and what the request adds stays in it.
func (s *scope) separate() *scope {
	out := newScope("")
	if s != nil {
		out.id, out.traits = s.person()
		if out.id != "" {
			out.flags = s.variants()
		}
	}
	return out
}

// WithUser returns a ctx that belongs to the user id: the flags, logs, errors and events made with it carry
// the user, and the variant of each flag that was read. traits says what the flag rules compare (the email, the
// company, the properties, the device). An id that is nobody ("", "null") returns the same ctx.
func (c *Client) WithUser(ctx context.Context, id string, traits ...Traits) (out context.Context) {
	ctx = orBackground(ctx)
	id = personID(id)
	if id == "" {
		return ctx
	}
	out = ctx
	if c != nil {
		defer c.guard("WithUser")
	}
	var t Traits
	for _, more := range traits {
		t = t.merge(readTraits(more))
	}
	// a user outside a request (a job) gets a context too, for the steps
	out = context.WithValue(withContext(ctx), scopeKey{}, childScope(scopeFrom(ctx), id, t))
	traced(func(t bridge.Tracing) { t.OnUser(out, id) })
	return out
}

// childScope is the scope of the user id, inside the current one (if any): it starts with the variants
// already read, and the user becomes the request's, if it did not have one yet.
func childScope(current *scope, id string, t Traits) *scope {
	s := newScope(id)
	s.traits = t
	if current == nil {
		return s
	}
	s.parent = current
	s.flags = current.variants()
	if known, before := current.person(); known == id {
		s.traits = before.merge(t)
	}
	root := current.root()
	root.mu.Lock()
	if root.id == "" || root.id == id {
		root.id, root.traits = id, root.traits.merge(s.traits)
	}
	root.mu.Unlock()
	return s
}

// root is the top scope: the request's, when there is one.
func (s *scope) root() *scope {
	for i := 0; s.parent != nil && i < maxNested; i++ {
		s = s.parent
	}
	return s
}

// person is the user and what the app said of them; "" for nobody.
func (s *scope) person() (id string, traits Traits) {
	if s == nil {
		return "", Traits{}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.id, s.traits
}

// variants is a copy of the variants that were read.
func (s *scope) variants() map[string]string {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return maps.Clone(s.flags)
}

// setVariant keeps the variant here and in each outer scope, up to the request's.
func (s *scope) setVariant(name, variant string) {
	for i := 0; s != nil && i < maxNested; i++ {
		s.mu.Lock()
		if len(s.flags) < maxVariants || s.flags[name] != "" {
			s.flags[name] = variant
		}
		s.mu.Unlock()
		s = s.parent
	}
}

// identify keeps what the app said of the same user, here and in the outer scopes, up to the request's.
func (s *scope) identify(id string, t Traits) {
	for i := 0; s != nil && i < maxNested; i++ {
		s.mu.Lock()
		if s.id == id {
			s.traits = s.traits.merge(t)
		}
		s.mu.Unlock()
		s = s.parent
	}
}

// ----- the error sent only once -----

// comparableError says whether the error can be a map key (a pointer, almost always). It looks at the value, and not
// only at the type: a struct with an any field is comparable, until the field holds a list.
func comparableError(e error) bool {
	return e != nil && reflect.ValueOf(e).Comparable()
}

// alreadySent says whether this error, or one from its chain, was already sent in this scope, and with which id.
func (s *scope) alreadySent(err error) (string, bool) {
	if s == nil {
		return "", false
	}
	root := s.root()
	root.mu.Lock()
	defer root.mu.Unlock()
	if len(root.sent) == 0 {
		return "", false
	}
	for _, e := range causes(err) {
		if !comparableError(e) {
			continue
		}
		if id, ok := root.sent[e]; ok {
			return id, true
		}
	}
	return "", false
}

// markSent remembers the error (the top of the chain, which is the one the app has at hand) as sent.
func (s *scope) markSent(err error, id string) {
	if s == nil || !comparableError(err) {
		return
	}
	root := s.root()
	root.mu.Lock()
	defer root.mu.Unlock()
	if root.sent == nil {
		root.sent = map[any]string{}
	}
	if len(root.sent) < maxSent {
		root.sent[err] = id
	}
}

// markPanicked marks the request's panic as sent. It returns false if it had already gone.
func (s *scope) markPanicked() bool {
	if s == nil {
		return true
	}
	root := s.root()
	root.mu.Lock()
	defer root.mu.Unlock()
	if root.panicked {
		return false
	}
	root.panicked = true
	return true
}
