package fita

// The user in ctx: what belongs to whom when a WithUser comes inside another, and the caps.

import (
	"context"
	"errors"
	"fmt"
	"testing"
)

// requestOf is the ctx of a request, as a middleware opens it.
func requestOf(ctx context.Context) context.Context { return openRequest(ctx, &request{}) }

func TestTheFirstUserIsTheOneOfTheRequest(t *testing.T) {
	c := newClient()
	request := requestOf(bg)
	if requestOf(request) != request {
		t.Fatal("the inner middleware uses the outer one's scope")
	}
	if who := whoIn(request); len(who) != 0 {
		t.Fatalf("the request does not have a user yet: %v", who)
	}
	if c.WithUser(request, "") != request {
		t.Fatal("without an id, the ctx is the same")
	}
	ana := c.WithUser(request, "ana")
	bia := c.WithUser(ana, "bia")
	for ctx, want := range map[*scope]string{scopeFrom(request): "ana", scopeFrom(ana): "ana", scopeFrom(bia): "bia"} {
		if id, _ := ctx.person(); id != want {
			t.Fatalf("got %q, want %q", id, want)
		}
	}
	// the variant goes up to the request, and the email belongs only to the same user
	scopeFrom(bia).setVariant("a", "on")
	if scopeFrom(request).variants()["a"] != "on" || scopeFrom(ana).variants()["a"] != "on" {
		t.Fatal("the variant did not go up")
	}
	scopeFrom(ana).identify("bia", Traits{Email: "bia@example.com"})
	if _, traits := scopeFrom(ana).person(); traits.Email != "" {
		t.Fatalf("another user's email: %q", traits.Email)
	}
}

func TestTheScopeDoesNotGrowForever(t *testing.T) {
	s := newScope("u1")
	for i := range maxVariants + 50 {
		s.setVariant(fmt.Sprint(i), "on")
	}
	s.setVariant("0", "off") // the one that is already there changes
	if v := s.variants(); len(v) != maxVariants || v["0"] != "off" {
		t.Fatalf("%d variants stayed, and the first one is %q", len(v), v["0"])
	}
	for range maxSent + 10 {
		s.markSent(errors.New("x"), "id")
	}
	if len(s.sent) != maxSent {
		t.Fatalf("%d errors stayed", len(s.sent))
	}
}

func TestThePanicOfARequestIsSentOnceEvenFromInside(t *testing.T) {
	request := requestOf(bg)
	inside := scopeFrom(newClient().WithUser(request, "ana"))
	if !inside.markPanicked() || scopeFrom(request).markPanicked() {
		t.Fatal("a panic seen from inside already counts for the request")
	}
}
