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
// fitahttp (and fitagin, fitaecho) puts a request scope, still without a user, in the ctx of each request.
// A WithUser inside it creates a user scope linked to it (parent): the variant that was read and the user
// go up to the request's, and the error the middleware sends at the end carries both. The request's scope
// is also the one that remembers what was already sent, so that the same error does not go twice (the
// handler's CaptureError and the middleware that sees the same error come back).
//
// A nil *scope is the one of a ctx with no user and no request: every method of it works, and does nothing.
type scope struct {
	mu      sync.Mutex
	id      string
	email   string
	company string
	flags   map[string]string
	parent  *scope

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

// withRequestScope returns ctx with a request scope, or the same ctx if it already has one (an inner
// middleware uses the outer middleware's).
func withRequestScope(ctx context.Context) context.Context {
	if scopeFrom(ctx) != nil {
		return ctx
	}
	return context.WithValue(ctx, scopeKey{}, newScope(""))
}

// WithUser returns a ctx that belongs to the user id: the flags, logs, errors and events made with it carry
// the user, and the variant of each flag that was read.
func (c *Client) WithUser(ctx context.Context, id string) (out context.Context) {
	ctx = orBackground(ctx)
	if id == "" {
		return ctx
	}
	out = context.WithValue(ctx, scopeKey{}, childScope(scopeFrom(ctx), id))
	if c != nil {
		defer c.guard("WithUser")
	}
	traced(func(t bridge.Tracing) { t.OnUser(out, id) })
	return out
}

// childScope is the scope of the user id, inside the current one (if any): it starts with the variants
// already read, and the user becomes the request's, if it did not have one yet.
func childScope(current *scope, id string) *scope {
	s := newScope(id)
	if current == nil {
		return s
	}
	s.parent = current
	s.flags = current.variants()
	root := current.root()
	root.mu.Lock()
	if root.id == "" {
		root.id = id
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

// person is the user and their email, or "".
func (s *scope) person() (id, email string) {
	if s == nil {
		return "", ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.id, s.email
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

// identify keeps the email and the company of the same user, which also apply to the flags.
func (s *scope) identify(id string, t Traits) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.id != id {
		return
	}
	if t.Email != "" {
		s.email = t.Email
	}
	if t.Company != "" {
		s.company = t.Company
	}
}

// flagContext is the user as the flag evaluation reads it.
func (s *scope) flagContext() map[string]any {
	if s == nil {
		return map[string]any{}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.id == "" {
		return map[string]any{}
	}
	context := map[string]any{"id": s.id}
	if s.email != "" {
		context["email"] = s.email
	}
	if s.company != "" {
		context["company"] = s.company
	}
	return context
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
