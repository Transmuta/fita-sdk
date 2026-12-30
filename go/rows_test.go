package fita

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"fita.sh/go/internal/bridge"
)

const rowOfAna = "Key (email)=(ana@example.com) already exists."

func TestTheValuesOfARowNeverGoInTheMessageOfAnError(t *testing.T) {
	driver := &pgError{Code: "23505", Message: "duplicate key", Detail: rowOfAna}
	full := "ERROR:   duplicate key (23505)\nDETAIL:  " + rowOfAna + "\nCONTEXT: line 1, column 5:\n\n      1 | insert ('ana@example.com')"
	for name, tc := range map[string]struct {
		err  error
		want string
	}{
		"the driver's own":       {fmt.Errorf("saving: %w", driver), "saving: duplicate key"},
		"with the detail":        {fmt.Errorf("saving: %w: %s", driver, driver.Detail), "saving: duplicate key: Key (email)=([redacted]) already exists."},
		"the whole text":         {errors.New("saving: " + full), "saving: ERROR:   duplicate key (23505)"},
		"in a group":             {errorGroup{errors: []error{errors.New(full)}}, "ERROR:   duplicate key (23505)"},
		"with where it was":      {fmt.Errorf("saving: %w: %s", &pgError{Code: "22P02", Message: "bad", Detail: "row of ana@example.com"}, "row of ana@example.com"), "saving: bad: [redacted]"},
		"without the driver":     {errors.New("saving (" + rowOfAna + ")"), "saving (Key (email)=([redacted]) already exists.)"},
		"a row that is refused":  {errors.New("x: Failing row contains (1, ana@example.com, (a))."), "x: Failing row contains ([redacted])."},
		"a where of the app":     {errors.New("no rows for f(a)=(b)"), "no rows for f(a)=(b)"},
		"a text with lines":      {errors.New("a\nDETAIL: b\nc"), "a\nDETAIL: b\nc"},
		"an empty detail":        {fmt.Errorf("saving: %w", &pgError{Code: "1", Message: "x"}), "saving: x"},
		"a Detail of its own":    {&appError{Detail: "too many carts"}, "too many carts"},
		"a nil pointer to a row": {fmt.Errorf("saving: %w", errors.Join((*nilRow)(nil))), "saving: nil"},
	} {
		if got := makePolicy(RedactOptions{}).exceptionText(tc.err); got != tc.want {
			t.Errorf("%s: got %q, want %q", name, got, tc.want)
		}
	}
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	err := fmt.Errorf("saving: %w: %s", errors.New(full), "x")
	c.CaptureError(bg, err, nil)
	c.Error(bg, "failed", Err(err))
	f.waitFor(t, "/api/1/envelope/", 1)
	f.waitFor(t, "/v1/logs", 1)
	for _, r := range append(f.at("/api/1/envelope/"), f.at("/v1/logs")...) {
		if strings.Contains(string(r.Body), "ana@example.com") {
			t.Errorf("%s: %s", r.Path, r.Body)
		}
	}
	sink := bridge.CurrentSink().(bridge.Errors)
	if sink.ErrorText(err) != "saving: ERROR:   duplicate key (23505)" || sink.WithoutRows(full) != "ERROR:   duplicate key (23505)" {
		t.Error("the texts of the span")
	}
}

type appError struct{ Detail string }

func (e *appError) Error() string { return e.Detail }

type nilRow struct{ Code, Detail string }

func (*nilRow) Error() string { return "nil" }
