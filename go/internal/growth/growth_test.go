package growth

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestTheMeasureSeesARuleThatIsQuadratic(t *testing.T) {
	limits := Limits{Part: 4, MaxRatio: 8, Tries: 5, MaxMS: 5000}
	var input Pieces
	if err := json.Unmarshal([]byte(`[["ab", 3000]]`), &input); err != nil {
		t.Fatal(err)
	}
	// each ab looks for an end that is not there, a byte at a time: strings.IndexByte reads many, and grows less
	quadratic := func(text string) {
		for i := 0; i < len(text); i += 2 {
			for at := i; at < len(text) && text[at] != 'z'; at++ {
			}
		}
	}
	ratio := 0.0
	for try := 0; try < 3 && ratio <= limits.MaxRatio; try++ { // a busy machine may make the part look slow once
		ratio = Ratio(t, limits, input, quadratic)
	}
	if ratio <= limits.MaxRatio {
		t.Errorf("a quadratic rule grew only %.1f times", ratio)
	}
	t.Logf("%.1f times", ratio)
	Check(t, limits, input, func(text string) { _ = strings.Count(text, "ab") })
}
