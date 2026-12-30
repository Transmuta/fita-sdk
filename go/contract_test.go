package fita

// The contract common to every SDK (contract/flags.json, redact.json, keys.json and errors.json; metrics.json has
// a file of its own), read from the file itself, with one subtest per case. What depends on Go (the format of the
// stack, cycles, the language's types) is in the other tests.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"

	"fita.sh/go/internal/contracterr"
	"fita.sh/go/internal/growth"
	"fita.sh/go/internal/secrets"
)

// contract reads a file from contract/, at the root of the repository. Outside it (the module downloaded from the
// mirror, which does not carry the folder), the test is skipped; in CI, FITA_CONTRACT=required makes its absence fail.
func contract(t *testing.T, name string) map[string]any {
	t.Helper()
	path := filepath.Join("..", "contract", name)
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.Getenv("FITA_CONTRACT") == "required" {
			t.Fatalf("the contract is not at %s: %v", path, err)
		}
		t.Skipf("without the contract/ folder (%v)", err)
	}
	return decodeJSON(t, raw).(map[string]any)
}

func decodeJSON(t *testing.T, raw []byte) any {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		t.Fatal(err)
	}
	return v
}

// sameJSON compares two values by the JSON each one writes.
func sameJSON(t *testing.T, got, want any) bool {
	t.Helper()
	g, err := dumps(got)
	if err != nil {
		t.Fatal(err)
	}
	w, err := dumps(want)
	if err != nil {
		t.Fatal(err)
	}
	return reflect.DeepEqual(decodeJSON(t, g), decodeJSON(t, w))
}

func list(v any) []map[string]any {
	var out []map[string]any
	for _, item := range v.([]any) {
		out = append(out, item.(map[string]any))
	}
	return out
}

func short(s string) string {
	if len(s) > 40 {
		return s[:40]
	}
	return s
}

func TestContractFlags(t *testing.T) {
	c := contract(t, "flags.json")
	cases := list(c["cases"])
	if len(cases) <= 50 {
		t.Fatalf("the file has only %d cases", len(cases))
	}
	for _, b := range list(c["buckets"]) {
		t.Run("bucket "+short(b["key"].(string))+"/"+short(b["id"].(string)), func(t *testing.T) {
			want, _ := b["bucket"].(json.Number).Int64()
			if got := bucket(b["key"].(string), b["id"].(string)); int64(got) != want {
				t.Fatalf("got %d, want %d", got, want)
			}
		})
	}
	for _, tc := range cases {
		t.Run(tc["name"].(string), func(t *testing.T) {
			got := evaluate(tc["flag"].(map[string]any), tc["context"].(map[string]any))
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %+v, want %v", got, tc["expected"])
			}
		})
	}
}

func contractPolicy(options map[string]any) *policy {
	var o RedactOptions
	for _, f := range asList(options["fields"]) {
		if s, ok := f.(string); ok {
			o.Fields = append(o.Fields, s)
		} else {
			o.FieldPatterns = append(o.FieldPatterns, regexp.MustCompile(f.(map[string]any)["regex"].(string)))
		}
	}
	for _, a := range asList(options["allow"]) {
		o.Allow = append(o.Allow, a.(string))
	}
	if p, ok := options["patterns"].(bool); ok && !p {
		o.DisablePatterns = true
	}
	return makePolicy(o)
}

// optionsOf is what a case asks of the redaction: in options, or in the case itself.
func optionsOf(tc map[string]any) map[string]any {
	if options, ok := tc["options"].(map[string]any); ok {
		return options
	}
	return tc
}

func asList(v any) []any {
	l, _ := v.([]any)
	return l
}

// contractCost runs the texts built to hang a search, and measures how the time grows with them.
func contractCost(t *testing.T, c map[string]any, block string, hide func(string) string) {
	var cases []struct {
		Name            string
		Input, Expected growth.Pieces
	}
	var limits growth.Limits
	for name, into := range map[string]any{block: &cases, "cost_growth": &limits} {
		raw, err := json.Marshal(c[name])
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(raw, into); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range cases {
		t.Run("cost "+tc.Name, func(t *testing.T) {
			if got, want := hide(tc.Input.Text(1)), tc.Expected.Text(1); got != want {
				t.Fatalf("got %.80q…, want %.80q…", got, want)
			}
			growth.Check(t, limits, tc.Input, func(text string) { hide(text) })
		})
	}
}

func TestContractRedact(t *testing.T) {
	c := contract(t, "redact.json")
	if c["redacted"] != Redacted {
		t.Fatalf("the mark is %q, and the contract says %q", Redacted, c["redacted"])
	}
	// a text that comes from outside (a request's address) cannot stop the app's goroutine
	if len(list(c["cost"])) < 10 || len(list(c["objects_cost"])) < 5 {
		t.Fatal("the file does not have the timing cases")
	}
	for _, block := range []string{"cost", "objects_cost"} {
		contractCost(t, c, block, func(text string) string { return makePolicy(RedactOptions{}).text(text) })
	}
	// version 2 replaces some cases of the first one
	v2 := c["v2"].(map[string]any)
	replaced := map[any]bool{}
	for _, name := range v2["replaces"].([]any) {
		replaced[name] = true
	}
	current := func(block string) []map[string]any {
		kept := slices.DeleteFunc(list(c[block]), func(tc map[string]any) bool { return replaced[tc["name"]] })
		return append(kept, list(v2[block])...)
	}
	var spaces []string
	for r := range rune(0x10000) {
		if secrets.IsBlank(r) {
			spaces = append(spaces, fmt.Sprintf("%04x", r))
		}
	}
	var want []string
	for _, code := range v2["spaces"].([]any) {
		want = append(want, fmt.Sprintf("%04s", strings.ToLower(code.(string))))
	}
	if slices.Sort(want); !slices.Equal(spaces, want) {
		t.Errorf("the spaces are %q, want %q", spaces, want)
	}
	for _, tc := range current("text") {
		t.Run("text "+tc["name"].(string), func(t *testing.T) {
			if got := contractPolicy(optionsOf(tc)).text(tc["input"].(string)); got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
		})
	}
	if len(list(c["objects"])) < 30 {
		t.Fatal("the file does not have the cases of an object turned into text")
	}
	for _, tc := range current("objects") {
		t.Run("object "+tc["name"].(string), func(t *testing.T) {
			p := contractPolicy(optionsOf(tc))
			got := p.text(tc["input"].(string))
			if got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
			if again := p.text(got); again != got {
				t.Fatalf("run again on the redacted text, got %q", again)
			}
		})
	}
	for _, tc := range current("fields") {
		t.Run("fields "+tc["name"].(string), func(t *testing.T) {
			p := contractPolicy(tc["options"].(map[string]any))
			if got := redact(tc["input"], p); !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
			if want, ok := tc["released"]; ok && !sameJSON(t, p.released, want) {
				t.Fatalf("released %v, want %v", p.released, want)
			}
		})
	}
	for _, tc := range list(c["ids"]) {
		t.Run("ids "+tc["name"].(string), func(t *testing.T) {
			if got := redactItem(tc["type"].(string), tc["input"], makePolicy(RedactOptions{})); !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["limits"]) {
		t.Run("limits "+tc["name"].(string), func(t *testing.T) {
			if got := redact(tc["input"], makePolicy(RedactOptions{})); !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("the result is not the expected one")
			}
		})
	}
}

func TestContractKeys(t *testing.T) {
	c := contract(t, "keys.json")
	for _, tc := range list(c["keys"]) {
		t.Run("key "+tc["input"].(string), func(t *testing.T) {
			got, problem := parseKey(tc["input"].(string))
			want := tc["expected"].(map[string]any)
			if _, isError := want["error"]; isError {
				if problem == "" {
					t.Fatalf("accepted %+v", got)
				}
				return
			}
			if problem != "" || !sameJSON(t, got, want) {
				t.Fatalf("got %+v (%s), want %v", got, problem, want)
			}
		})
	}
	for _, tc := range list(c["hosts"]) {
		t.Run("host "+tc["input"].(string), func(t *testing.T) {
			want, _ := tc["expected"].(string)
			if got := safeHost(tc["input"].(string)); got != want {
				t.Fatalf("got %q, want %q", got, want)
			}
		})
	}
	for _, tc := range list(c["regions"]) {
		t.Run("region "+tc["region"].(string), func(t *testing.T) {
			if got := regionHost(tc["region"].(string)); got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
		})
	}
}

func TestContractErrors(t *testing.T) {
	c := contract(t, "errors.json")
	for _, tc := range list(c["chains"]) {
		t.Run("chain "+tc["name"].(string), func(t *testing.T) {
			// it builds from the inside out: the last one in the list is the deepest cause
			var err error
			chain := list(tc["chain"])
			for i := len(chain) - 1; i >= 0; i-- {
				msg := chain[i]["value"].(string)
				switch chain[i]["type"] {
				case "TypeError":
					err = &contracterr.TypeError{Msg: msg, Cause: err}
				case "Error":
					err = &contracterr.Error{Msg: msg, Cause: err}
				default:
					t.Fatalf("type without a match in the test: %v", chain[i]["type"])
				}
			}
			var got []map[string]any
			for _, v := range makePolicy(RedactOptions{}).exceptionValues(err, nil) {
				got = append(got, map[string]any{"type": v["type"], "value": v["value"]})
			}
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["envelopes"]) {
		t.Run("envelope "+string(tc["expected_length"].(json.Number)), func(t *testing.T) {
			out, err := envelope(tc["event"].(map[string]any), map[string]string{"name": "t", "version": "0"})
			if err != nil {
				t.Fatal(err)
			}
			parts := bytes.Split(out, []byte("\n"))
			if len(parts) != 4 || len(parts[3]) != 0 {
				t.Fatalf("the envelope does not have three lines: %q", out)
			}
			var item struct {
				Type   string `json:"type"`
				Length int    `json:"length"`
			}
			if err := json.Unmarshal(parts[1], &item); err != nil || item.Type != "event" || item.Length != len(parts[2]) {
				t.Fatalf("the item says %+v, and the event has %d bytes", item, len(parts[2]))
			}
			want, _ := tc["expected_length"].(json.Number).Int64()
			if int64(len(parts[2])) != want {
				t.Fatalf("the event has %d bytes, want %d", len(parts[2]), want)
			}
		})
	}
}
