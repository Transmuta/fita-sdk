package fita

// The evaluation of a flag for a user, identical to Fita's.
//
// The cases in contract/flags.json are computed by the api, and every SDK that decides on the server must
// reach the same answer. When you change any line here, run the contract.
//
// The sampling is fixed: the user's bucket is the first 4 bytes of the SHA-256 of "<flag>:<id>", modulo 10
// thousand, and the split's bucket uses "<flag>:split:<id>". Two things to watch when porting it:
//
//   - the order of the variants in the split is by UTF-8 bytes (Erlang's), and not by characters;
//   - the rounding is Elixir's: half goes away from zero.
//
// The rules arrive as JSON read with UseNumber: the number stays as it came, so that its text is the one
// the api would write.

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// decision is what the user gets: the variant and its value.
type decision struct {
	Variant string `json:"variant"`
	Value   string `json:"value"`
}

// asNumber reads a number from the rules.
func asNumber(v any) (float64, bool) {
	n, ok := v.(json.Number)
	if !ok {
		return 0, false
	}
	f, err := n.Float64()
	return f, err == nil
}

// jsNumber is JS's String(n), which is the api's text/1 for a number: 30.0 becomes "30".
func jsNumber(v float64) string {
	size := math.Abs(v)
	switch {
	case v == 0:
		return "0" // -0 too
	case v == math.Trunc(v) && size < 1e21:
		return strconv.FormatFloat(v, 'f', 0, 64)
	case size >= 1e-6 && size < 1e21:
		return strconv.FormatFloat(v, 'f', -1, 64)
	}
	// Go writes the exponent with two digits (1.5e-07), and JS without the zero
	return strings.Replace(strconv.FormatFloat(v, 'e', -1, 64), "e-0", "e-", 1)
}

// flagText is the text of a value, like the api's text/1: numbers and booleans become text; everything
// else is empty.
func flagText(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case bool:
		if x {
			return "true"
		}
		return "false"
	case json.Number:
		s := string(x)
		if !strings.ContainsAny(s, ".eE") {
			if i, err := strconv.ParseInt(s, 10, 64); err == nil {
				return strconv.FormatInt(i, 10)
			}
			return s
		}
		f, err := strconv.ParseFloat(s, 64)
		if err != nil {
			return ""
		}
		return jsNumber(f)
	case float64:
		if math.IsInf(x, 0) || math.IsNaN(x) {
			return ""
		}
		return jsNumber(x)
	}
	return ""
}

// bucket is the bucket, from 0 to 9999, of id in the flag key.
func bucket(key, id string) int {
	sum := sha256.Sum256([]byte(strings.ToValidUTF8(key+":"+id, "�")))
	return int(binary.BigEndian.Uint32(sum[:4]) % 10000)
}

// buckets is how many of the 10 thousand buckets fit in a percentage. math.Round takes half away from zero,
// like Elixir's round/1.
func buckets(percent float64) int { return int(math.Round(percent * 100)) }

// inside says whether the user fell within the rule's fraction.
func inside(key, id string, percent any) bool {
	p, ok := asNumber(percent)
	// from 100 up, everyone (with or without an id), as Fita decides
	if ok && p >= 100 {
		return true
	}
	return ok && id != "" && bucket(key, id) < buckets(p)
}

// split is the variant the user fell into in the rule's split. false: the split does not reach them.
func split(key, id string, shares any) (string, bool) {
	point := 0
	if id != "" {
		point = bucket(key+":split", id)
	}
	m, _ := shares.(map[string]any)
	type share struct {
		name string
		pct  float64
	}
	entries := make([]share, 0, len(m))
	for name, raw := range m {
		if pct, ok := asNumber(raw); ok && pct > 0 {
			entries = append(entries, share{name, pct})
		}
	}
	// Go's string comparison is by bytes: the UTF-8 order, Erlang's
	sort.Slice(entries, func(i, j int) bool { return entries[i].name < entries[j].name })
	upto := 0
	for _, e := range entries {
		upto += buckets(e.pct)
		if point < upto {
			return e.name, true
		}
	}
	return "", false
}

// matches says whether the rule is about this user. A rule in a shape the SDK does not know matches nobody.
func matches(whoRaw any, context map[string]any) bool {
	who, ok := whoRaw.(map[string]any)
	if !ok {
		return false
	}
	if who["kind"] == "everyone" {
		return true
	}
	raw, ok := who["value"]
	if !ok {
		return false
	}
	value := flagText(raw)
	switch who["kind"] {
	case "people":
		return inList(value, flagText(context["id"]), flagText(context["email"]))
	case "company":
		return value != "" && flagText(context["company"]) == value
	case "property":
		return matchesProperty(who, value, context)
	case "device":
		return flagText(context["device"]) == value
	case "cohort":
		return inCohort(value, context["cohorts"])
	}
	return false
}

// inList looks for the user, by id or by email, in a comma-separated list.
func inList(list, id, email string) bool {
	for _, item := range strings.Split(list, ",") {
		item = strings.TrimSpace(item)
		if item != "" && (item == id || item == email) {
			return true
		}
	}
	return false
}

func matchesProperty(who map[string]any, value string, context map[string]any) bool {
	prop, hasProp := who["prop"]
	op, hasOp := who["op"]
	if !hasProp || !hasOp {
		return false
	}
	// a property the user does not have counts as empty
	props, _ := context["properties"].(map[string]any)
	equal := flagText(props[flagText(prop)]) == value
	return equal != (op == "!=")
}

// inCohort looks for the cohort among those in the context, a list or a single one.
func inCohort(wanted string, cohorts any) bool {
	listed, ok := cohorts.([]any)
	if !ok {
		listed = []any{cohorts}
	}
	return slices.Contains(listed, any(wanted))
}

// decideVariant is the variant of the first rule that matches the user.
func decideVariant(flag map[string]any, context map[string]any) (string, bool) {
	id := flagText(context["id"])
	key := flagText(flag["key"])
	rules, _ := flag["rules"].([]any)
	for _, raw := range rules {
		rule, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		if matches(rule["who"], context) && inside(key, id, rule["percent"]) {
			if variant, ok := split(key, id, rule["split"]); ok {
				return variant, true
			}
		}
	}
	return "", false
}

// evaluate returns the variant and the value the user gets. A variant the flag no longer has becomes the fallback.
func evaluate(flag map[string]any, context map[string]any) decision {
	chosen := flag["fallback"]
	if on, _ := flag["on"].(bool); on {
		if v, ok := decideVariant(flag, context); ok {
			chosen = v
		} else if rest := flag["rest"]; rest != nil {
			chosen = rest
		}
	}
	variant := findVariant(flag, chosen)
	if variant == nil {
		chosen = flag["fallback"]
		variant = findVariant(flag, chosen)
	}
	name, _ := chosen.(string)
	return decision{Variant: name, Value: flagText(variant["value"])}
}

// findVariant is the flag's variant with this name, or nil.
func findVariant(flag map[string]any, key any) map[string]any {
	list, _ := flag["variants"].([]any)
	for _, v := range list {
		if m, ok := v.(map[string]any); ok && m["key"] == key {
			return m
		}
	}
	return nil
}

// citesCohort says whether this flag's rules ask for the cohort (which only the api knows).
func citesCohort(flag map[string]any) bool {
	if on, _ := flag["on"].(bool); !on {
		return false
	}
	rules, _ := flag["rules"].([]any)
	for _, raw := range rules {
		if rule, ok := raw.(map[string]any); ok {
			if who, ok := rule["who"].(map[string]any); ok && who["kind"] == "cohort" {
				return true
			}
		}
	}
	return false
}

// isFlagRules says whether the flag has the shape GET /v1/flags/rules delivers.
func isFlagRules(v any) bool {
	m, ok := v.(map[string]any)
	if !ok {
		return false
	}
	_, k := m["key"].(string)
	_, f := m["fallback"].(string)
	_, o := m["on"].(bool)
	_, vs := m["variants"].([]any)
	_, rs := m["rules"].([]any)
	return k && f && o && vs && rs
}
