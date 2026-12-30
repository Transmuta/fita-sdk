package fita

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"regexp"
	"strings"
	"syscall"
	"testing"
	"time"

	"fita.sh/go/internal/secrets"
)

func clean(v any) any { return redact(v, makePolicy(RedactOptions{})) }

func asJSON(t *testing.T, v any) string {
	t.Helper()
	out, err := dumps(v)
	if err != nil {
		t.Fatalf("it did not become JSON: %v", err)
	}
	return string(out)
}

type order struct {
	ID       int    `json:"id"`
	Password string `json:"password"`
	Internal string `json:"-"`
	Customer string
	hidden   string
}

type status int

func (s status) String() string { return [...]string{"open", "paid"}[s] }

type badJSON struct{}

// quota is an error over a number, like syscall.Errno and so many codes from C libraries.
type quota int

func (quota) Error() string { return "quota exceeded" }

// reason is an error over a text that also has String.
type reason string

func (r reason) Error() string  { return "reason: " + string(r) }
func (r reason) String() string { return string(r) }

func TestAnErrorThatIsANumberOrATextGoesWithItsMessage(t *testing.T) {
	for want, v := range map[string]any{
		`{"code":"ENOENT","errno":2,"message":"no such file or directory","name":"Errno"}`: syscall.ENOENT,
		`{"message":"quota exceeded","name":"quota"}`:                                      quota(3),
		`{"message":"reason: token=[redacted]","name":"reason"}`:                           reason("token=abc"),
	} {
		if got := asJSON(t, clean(v)); got != want {
			t.Errorf("%T: got %s, want %s", v, got, want)
		}
	}
}

func (badJSON) MarshalJSON() ([]byte, error) { return nil, errors.New("I do not know") }

func TestRedactNeverPanicsWithCyclesPanicsFunctionsAndDepth(t *testing.T) {
	m := map[string]any{"a": 1}
	m["me"] = m
	list := []any{1}
	list = append(list, nil)
	list[1] = list
	deep := map[string]any{}
	cur := deep
	for range 15 {
		next := map[string]any{}
		cur["n"] = next
		cur = next
	}
	got := asJSON(t, clean(map[string]any{
		"cycle": m, "list": list, "deep": deep, "f": func() {}, "explode": explodes{},
		"bad": badJSON{}, "nilptr": (*order)(nil), "inf": 1 / zero(),
	}))
	for _, want := range []string{`"me":"[circular]"`, `"[circular]"`, `"[…]"`, `"explode":"[unreadable]"`, `"bad":"[unreadable]"`, `"nilptr":null`, `"inf":"+Inf"`} {
		if !strings.Contains(got, want) {
			t.Fatalf("%s is missing from %s", want, got)
		}
	}
	if strings.Contains(got, `"f"`) {
		t.Fatalf("the function went out: %s", got)
	}
}

func TestTheSameObjectInTwoPlacesIsNotACycle(t *testing.T) {
	shared := map[string]any{"x": 1}
	got := asJSON(t, clean(map[string]any{"a": shared, "b": shared}))
	if got != `{"a":{"x":1},"b":{"x":1}}` {
		t.Fatalf("%s", got)
	}
}

func TestBytesTimesStructsErrorsAndOthers(t *testing.T) {
	when := time.Date(2026, 12, 15, 10, 30, 0, 0, time.FixedZone("BRT", -3*3600))
	got := asJSON(t, clean(map[string]any{
		"bytes":    []byte("abc"),
		"when":     when,
		"duration": 1500 * time.Millisecond,
		"order":    &order{ID: 7, Password: "x", Internal: "y", Customer: "Ana", hidden: "z"},
		"status":   status(1),
		"error":    fmt.Errorf("save: %w", errors.New("disk")),
		"list":     []string{"529.982.247-25", "ok"},
		"map":      map[int]string{2: "b", 1: "a"},
	}))
	want := `{"bytes":"[3 bytes]","duration":"1.5s","error":{"cause":{"message":"disk","name":"errorString"},"message":"save: disk","name":"wrapError"},"list":["[redacted]","ok"],"map":{"1":"a","2":"b"},"order":{"Customer":"Ana","id":7,"password":"[redacted]"},"status":"paid","when":"2026-12-15T13:30:00Z"}`
	if got != want {
		t.Fatalf("\ngot  %s\nwant %s", got, want)
	}
}

func TestARegexField(t *testing.T) {
	p := makePolicy(RedactOptions{FieldPatterns: []*regexp.Regexp{regexp.MustCompile(`^internal_`)}})
	got := asJSON(t, redact(map[string]any{"internal_x": 1, "external_internal": 2}, p))
	if got != `{"external_internal":2,"internal_x":"[redacted]"}` {
		t.Fatalf("%s", got)
	}
}

func TestTheLongTextIsCutByCharactersAndNotByBytes(t *testing.T) {
	text := strings.Repeat("ã", maxString+5) // two bytes each, on purpose
	got := makePolicy(RedactOptions{}).text(text)
	if !strings.HasSuffix(got, "…") || len([]rune(got)) != maxString+1 {
		t.Fatalf("cut at %d characters", len([]rune(got)))
	}
}

func TestADocumentRunLongerThan19DigitsIsNotACardButTheCardBeforeASpaceIs(t *testing.T) {
	for in, want := range map[string]string{
		"12345678901234567890123":  "12345678901234567890123",
		"4111 1111 1111 1111 2222": "[redacted] 2222",
		// a number that touches a letter is not a document (the release's SHA, a hexadecimal id)
		"a4111111111111111b":   "a4111111111111111b",
		"a 4111111111111111 b": "a [redacted] b",
		"52998224725-":         "[redacted]-",
	} {
		if got := makePolicy(RedactOptions{}).text(in); got != want {
			t.Fatalf("%q became %q, want %q", in, got, want)
		}
	}
}

func TestFramesGoFromTheOldestToTheNewestWithoutSourceAndLibrariesAreNotInApp(t *testing.T) {
	frames := stackFrames(false)
	top := frames[len(frames)-1]
	if top["function"] != "TestFramesGoFromTheOldestToTheNewestWithoutSourceAndLibrariesAreNotInApp" || top["module"] != ownPrefix {
		t.Fatalf("the top: %v", top)
	}
	var runner map[string]any
	for _, f := range frames {
		if f["module"] == "testing" {
			runner = f
		}
	}
	if runner == nil || runner["in_app"] != false {
		t.Fatalf("the standard library's frame: %v", runner)
	}
	if inApp("github.com/thirdparty/lib") != true && appModule == "" {
		t.Fatal("without the app's module, what is not standard counts as the app's")
	}
	if inApp("main") != true || inApp("net/http") != false || inApp(ownPrefix) != false {
		t.Fatal("in_app")
	}
}

type loopErr struct{ next error }

func (e *loopErr) Error() string { return "loop" }
func (e *loopErr) Unwrap() error { return e.next }

type sliceErr struct{ items []int }

func (e sliceErr) Error() string { return "list" }

func TestACauseCycleDoesNotHang(t *testing.T) {
	a := &loopErr{}
	b := &loopErr{next: a}
	a.next = b
	if got := makePolicy(RedactOptions{}).exceptionValues(a, nil); len(got) != 2 {
		t.Fatalf("the chain: %v", got)
	}
	// a type that cannot be a map key does not bring it down
	if got := makePolicy(RedactOptions{}).exceptionValues(sliceErr{[]int{1}}, nil); len(got) != 1 {
		t.Fatalf("the chain: %v", got)
	}
}

// The message is Portuguese on purpose: accents and an emoji take more bytes than characters.
func TestTheEnvelopeCountsBytesEvenWithAccents(t *testing.T) {
	out, err := envelope(map[string]any{"event_id": "x", "message": "ação 😀 <b>"}, sdkInfo)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(out), "\n")
	var item map[string]any
	_ = json.Unmarshal([]byte(lines[1]), &item)
	if int(item["length"].(float64)) != len(lines[2]) || !strings.Contains(lines[2], "<b>") {
		t.Fatalf("%q", out)
	}
}

func TestNumbersBecomeTextLikeTheAPI(t *testing.T) {
	for in, want := range map[any]string{
		json.Number("30.0"): "30", json.Number("30"): "30", json.Number("0.1"): "0.1", json.Number("1e21"): "1e+21",
		json.Number("1.5e-7"): "1.5e-7", json.Number("123456789012345678901234"): "123456789012345678901234",
		12.5: "12.5", true: "true", nil: "", "x": "x",
	} {
		if got := flagText(in); got != want {
			t.Fatalf("%v became %q, want %q", in, got, want)
		}
	}
}

func TestEventIDIsAUUIDInHex(t *testing.T) {
	one, other := eventID(), eventID()
	if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(one) || one == other {
		t.Fatal("id")
	}
}

// The app's types over the language's types, which are common in a log.
type (
	plan      string
	planName  string
	cents     int64
	ratio     float32
	active    bool
	flagBits  uint8
	rawBytes  []byte
	textOnly  struct{ v string }
	jsonOnly  struct{ v string }
	coords    struct{ x, y int }
	brokenKey struct{ x int }
)

func (planName) String() string                 { return "pro plan, cpf 529.982.247-25" }
func (t textOnly) MarshalText() ([]byte, error) { return []byte("token=" + t.v), nil }
func (j jsonOnly) MarshalJSON() ([]byte, error) {
	return []byte(`{"password":"x","v":"` + j.v + `"}`), nil
}
func (brokenKey) String() string { panic("it broke") }

func TestTheTypesOfTheAppGoAsTheValueTheyHold(t *testing.T) {
	for want, v := range map[string]any{
		`"token=[redacted]"`:                plan("token=abc"),
		`"pro plan, cpf [redacted]"`:        planName("x"),
		`1990`:                              cents(1990),
		`0.5`:                               ratio(0.5),
		`true`:                              active(true),
		`7`:                                 flagBits(7),
		`"[3 bytes]"`:                       rawBytes("abc"),
		`"token=[redacted] "`:               textOnly{"abc "},
		`{"password":"[redacted]","v":"1"}`: jsonOnly{"1"},
		`"(1+2i)"`:                          complex(1, 2),
		`1.25`:                              float32(1.25),
		`12345678901234567890`:              json.Number("12345678901234567890"),
		`[1,null,"x"]`:                      []any{1, func() {}, "x"},
		`null`:                              func() {},
		`{"1":"a","{1 2}":"b"}`:             map[any]any{1: "a", coords{1, 2}: "b"},
		// fmt already catches a String that breaks, and the field name becomes its warning
		`{"%!v(PANIC=String method: it broke)":1}`: map[brokenKey]int{{1}: 1},
	} {
		if got := asJSON(t, clean(v)); got != want {
			t.Errorf("%T: got %s, want %s", v, got, want)
		}
	}
}

func TestRedactFieldsAndPatternsThatAreEmptyHideNothing(t *testing.T) {
	p := makePolicy(RedactOptions{Fields: []string{"", "--"}, Allow: []string{"__"}, FieldPatterns: []*regexp.Regexp{nil}})
	if got := asJSON(t, redact(map[string]any{"order": 1}, p)); got != `{"order":1}` || len(p.released) != 0 {
		t.Fatalf("%s, refused %v", got, p.released)
	}
}

// brokenErr is one of the app's errors that breaks in everything.
type brokenErr struct{}

func (*brokenErr) Error() string { panic("it broke") }
func (*brokenErr) Unwrap() error { panic("it broke") }

type brokenList struct{ error }

func (brokenList) Unwrap() []error { panic("it broke") }

func TestAnErrorThatBreaksIsStillSent(t *testing.T) {
	got := makePolicy(RedactOptions{}).exceptionValues(&brokenErr{}, nil)
	if len(got) != 1 || got[0]["value"] != "<brokenErr>" || got[0]["type"] != "brokenErr" {
		t.Fatalf("the error: %v", got)
	}
	if got := makePolicy(RedactOptions{}).exceptionValues(brokenList{errors.New("the list")}, nil); len(got) != 1 || got[0]["value"] != "the list" {
		t.Fatalf("the error with a list that breaks: %v", got)
	}
	// an unnamed type goes with its shape
	if got := makePolicy(RedactOptions{}).exceptionValues(struct{ error }{errors.New("x")}, nil); got[0]["type"] != "struct { error }" || got[0]["module"] != nil {
		t.Fatalf("the unnamed type: %v", got)
	}
}

func TestTheStackSaysWhatIsFromTheApp(t *testing.T) {
	previous := appModule
	t.Cleanup(func() { appModule = previous })
	appModule = "github.com/shop/checkout"
	for pkg, want := range map[string]bool{
		"main": true, "github.com/shop/checkout": true, "github.com/shop/checkout/billing": true,
		"github.com/shop/checkout-old": false, "github.com/thirdparty/lib": false, "net/http": false, ownPrefix + "/fitahttp": false,
	} {
		if inApp(pkg) != want {
			t.Errorf("%s: want %v", pkg, want)
		}
	}
	if pkg, fn := splitFunction("nodot"); pkg != "" || fn != "nodot" {
		t.Errorf("the function without a package: %q %q", pkg, fn)
	}
}

func deepFrames(n int) []map[string]any {
	if n == 0 {
		return stackFrames(false)
	}
	return deepFrames(n - 1)
}

func TestADeepStackKeepsTheFramesNearTheError(t *testing.T) {
	frames := deepFrames(100)
	if len(frames) != maxFrames || frames[0]["function"] != "deepFrames" || frames[maxFrames-1]["function"] != "deepFrames" {
		t.Fatalf("got %d", len(frames))
	}
}

func TestNumbersOutsideWhatJSONHasBecomeEmptyText(t *testing.T) {
	for in, want := range map[any]string{
		json.Number("1e400"): "", math.NaN(): "", math.Inf(1): "", json.Number("-0.5"): "-0.5", json.Number("-0.0"): "0",
		json.Number("0.0000001"): "1e-7", json.Number("0.000001"): "0.000001", false: "false", json.Number("2.5e-10"): "2.5e-10",
	} {
		if got := flagText(in); got != want {
			t.Errorf("%v became %q, want %q", in, got, want)
		}
	}
}

func TestTheNamesAlreadyDecidedHaveACap(t *testing.T) {
	p := makePolicy(RedactOptions{})
	for range 2 {
		for i := range maxKnownNames + 50 {
			if !p.IsSecretName(fmt.Sprintf("token_%d", i), secrets.Other) || p.IsSecretName(fmt.Sprintf("order_%d", i), secrets.Other) {
				t.Fatal("the decision")
			}
		}
	}
	if !p.IsSecretName("tokens", secrets.Other) || p.IsSecretName("tokens", secrets.Number) {
		t.Fatal("the kind of the value is part of it")
	}
	before := len(p.known.hide)
	p.IsSecretName(strings.Repeat("a", maxKnownName+1), secrets.Other)
	if before > maxKnownNames || len(p.known.hide) != before {
		t.Fatalf("%d names kept", before)
	}
}

// TestAnUnusualSpaceDoesNotLetASecretThrough has the spaces outside ASCII, and the characters that only some languages
// take for one: a value goes on after those.
func TestAnUnusualSpaceDoesNotLetASecretThrough(t *testing.T) {
	const spaces = "\u00a0\ufeff\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
	p := makePolicy(RedactOptions{})
	for _, r := range spaces + "\u0085\u001c\u001d\u001e\u001f" {
		s := string(r)
		for _, text := range []string{
			s + "token=abc1", "a" + s + "password=abc1", "a " + s + "api_key=abc1" + s, "{" + s + "token:abc1" + s + "}",
			"Bearer" + s + "abc1abc1", "Authorization:" + s + "Bearer" + s + "abc1abc1", "http://shop:a" + s + "abc1@db.example/x", s + "http://shop:abc1@db.example" + s,
		} {
			if got := p.text(text); strings.Contains(got, "abc1") {
				t.Errorf("%q became %q", text, got)
			}
		}
		if got := asJSON(t, clean(map[string]any{s + "password" + s: "abc1"})); strings.Contains(got, "abc1") {
			t.Errorf("a field: %s", got)
		}
		// the name after the Bearer keeps its value hidden
		if text := "Bearer" + s + "my_password=abc1"; strings.Contains(p.text(text), "abc1") {
			t.Errorf("%q became %q", text, p.text(text))
		}
		// the rest after the token of a field goes with it
		if text := "Authorization:" + s + "Bearer" + s + "abc1abc1" + s + "abc1"; strings.Contains(p.text(text), "abc1") {
			t.Errorf("%q became %q", text, p.text(text))
		}
		// nobody knows which side of it the secret is on
		text, want := "token=abc1"+s+"def", "token="+Redacted
		if got := p.text(text); got != want {
			t.Errorf("%q became %q", text, got)
		}
		// a step is written in one line before the redaction
		if got := asJSON(t, clean(makePolicy(RedactOptions{}).logStep("info", text, ""))); strings.Contains(got, "def") {
			t.Errorf("the step: %s", got)
		}
	}
}
