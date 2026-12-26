package fita

// What can never get in the app's way, in the cases where it uses the SDK in an unusual way: the nil client, the
// error that cannot be a map key and the defect inside the SDK itself.

import (
	"errors"
	"log/slog"
	"testing"
	"time"
)

// An app that keeps the *Client in a field and did not start it in every environment calls the methods on a nil.
func TestANilClientDoesNothingInEveryMethod(t *testing.T) {
	var c *Client
	c.Init(Options{Key: testKey})
	c.Debug(bg, "x", nil)
	c.Info(bg, "x", nil)
	c.Warn(bg, "x", nil)
	c.Error(bg, "x", nil)
	c.Identify(bg, "u1", Traits{Email: "ana@example.com"})
	c.Track(bg, "purchased", nil)
	c.Metric("queue", 1, nil)
	c.Heartbeat("backup")
	ran := false
	if err := c.WithHeartbeat("backup", func() error { ran = true; return nil }); err != nil || !ran {
		t.Fatal("the job runs all the same")
	}
	if len(c.AllFlags(bg))+len(c.BrowserFlags(bg)) != 0 || contextFrom(c.WithFields(bg, Fields{"a": 1})).fields["a"] != 1 {
		t.Fatal("the flags or the fields of a nil client")
	}
	if id := c.CaptureError(bg, errors.New("x"), nil); id != "" {
		t.Fatalf("the id of an error that was not sent: %q", id)
	}
	if !c.Flag(bg, "a", true) || c.Flag(bg, "a", false) || c.Variant(bg, "a", "blue") != "blue" {
		t.Fatal("without a client, the flag is the fallback")
	}
	if c.Ready(time.Second) || !c.Flush(time.Second) || !c.Close(time.Second) {
		t.Fatal("the Ready, the Flush or the Close of a nil client")
	}
	if id, _ := scopeFrom(c.WithUser(bg, "u1")).person(); id != "u1" {
		t.Fatalf("ctx carries the user all the same: %q", id)
	}
	// slog asks for the level before writing
	slog.New(c.SlogHandler(nil)).InfoContext(bg, "x")
	slog.New(c.SlogHandler(slog.DiscardHandler)).InfoContext(bg, "x")
	c.Logger().InfoContext(bg, "x")
}

// listError has a type that Go says is comparable, with a value inside that is not: using it as a map key is a
// panic.
type listError struct{ detail any }

func (e listError) Error() string { return "list" }

func TestAnErrorThatCannotBeAMapKeyIsSentInsideARequestToo(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{})
	ctx := c.WithUser(bg, "u1")
	for _, err := range []error{errors.New("before"), listError{[]int{1}}} {
		if id := c.CaptureError(ctx, err, nil); id == "" {
			t.Fatalf("the error %q was not sent: %s", err, out.String())
		}
	}
	c.Flush(2 * time.Second)
	if n := len(f.at("/api/1/envelope/")); n != 2 {
		t.Fatalf("expected both errors, got %d: %s", n, out.String())
	}
}
