// Package growth measures the cost of a search by how the time grows with the text (cost_growth, in the contract), so
// that a slow machine passes and a quadratic rule does not. Only the tests import it.
package growth

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Limits are the ones the contract gives.
type Limits struct {
	Part     int     `json:"part"`      // how many times the small text goes into the whole one
	MaxRatio float64 `json:"max_ratio"` // how many times longer the whole one may take
	Tries    int     `json:"tries"`
	MaxMS    int     `json:"max_ms"` // only against a hang
}

// Pieces are a text in repeated pieces: [text, times].
type Pieces []Piece

// Piece is a text, and how many times it goes.
type Piece struct {
	Text  string
	Times int
}

// UnmarshalJSON reads [text, times].
func (p *Piece) UnmarshalJSON(raw []byte) error {
	return json.Unmarshal(raw, &[]any{&p.Text, &p.Times})
}

// Text is the whole text, with each piece's times divided by part.
func (p Pieces) Text(part int) string {
	var b strings.Builder
	for _, piece := range p {
		b.WriteString(strings.Repeat(piece.Text, max(1, piece.Times/part)))
	}
	return b.String()
}

// timeOf is the time of one run, as the best of tries, each with enough runs for the clock to see.
func timeOf(tries int, run func()) time.Duration {
	best := time.Hour
	for range tries {
		runs, start := 0, time.Now()
		for time.Since(start) < time.Millisecond {
			run()
			runs++
		}
		best = min(best, time.Since(start)/time.Duration(runs))
	}
	return best
}

// Ratio is how many times longer the whole text takes than the small one.
func Ratio(t testing.TB, l Limits, input Pieces, run func(text string)) float64 {
	t.Helper()
	whole, small := input.Text(1), input.Text(l.Part)
	best := 0.0
	for try := range l.Tries {
		few := timeOf(l.Tries, func() { run(small) })
		all := timeOf(l.Tries, func() { run(whole) })
		if all > time.Duration(l.MaxMS)*time.Millisecond {
			t.Fatalf("took %s", all)
		}
		if ratio := float64(all) / float64(few); try == 0 || ratio < best {
			best = ratio
		}
		if best <= l.MaxRatio {
			break
		}
	}
	return best
}

// Check fails when the time grows more than the limit.
func Check(t testing.TB, l Limits, input Pieces, run func(text string)) {
	t.Helper()
	ratio := Ratio(t, l, input, run)
	if t.Logf("%.1f times", ratio); ratio > l.MaxRatio {
		t.Errorf("the whole text takes %.1f times longer than a part of it, and the cap is %.0f", ratio, l.MaxRatio)
	}
}
