package querytext

import (
	"encoding/json"
	"maps"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"

	"fita.sh/go/internal/growth"
)

type span struct {
	Name       string
	Attributes map[string]any
}

func TestContractQueries(t *testing.T) {
	raw, err := os.ReadFile("../../../contract/driver_text.json")
	if err != nil {
		if os.Getenv("FITA_CONTRACT") == "required" {
			t.Fatal(err)
		}
		t.Skipf("without the contract/ folder (%v)", err)
	}
	var contract struct {
		Queries []struct{ Name, System, Operation, Input, Expected string }
		Names   []struct{ Name, System, Span, Query, Expected string } `json:"query_names"`
		Spans   []struct {
			Name           string
			Span, Expected span
		} `json:"query_spans"`
		Cost []struct {
			Name, System    string
			Input, Expected growth.Pieces
		} `json:"query_cost"`
		Redis        []string      `json:"redis_commands"`
		Modules      []string      `json:"redis_modules"`
		Mongo        []string      `json:"mongodb_commands"`
		OnCollection []string      `json:"mongodb_on_collection"`
		Growth       growth.Limits `json:"cost_growth"`
	}
	if err := json.Unmarshal(raw, &contract); err != nil {
		t.Fatal(err)
	}
	if len(contract.Queries) < 56 || len(contract.Names) < 4 || len(contract.Spans) < 8 || len(contract.Cost) < 6 {
		t.Fatal("the file does not have every case")
	}
	for _, tc := range contract.Queries {
		got := Hide(tc.Input, tc.System, tc.Operation)
		if got != tc.Expected {
			t.Errorf("%s: got %q, want %q", tc.Name, got, tc.Expected)
		}
		// the span of fitasql goes through it twice
		if again := Hide(got, tc.System, tc.Operation); again != got {
			t.Errorf("%s: run again, got %q, want %q", tc.Name, again, got)
		}
	}
	for _, tc := range contract.Names {
		attributes := map[string]any{"db.system": tc.System, "db.statement": tc.Query}
		if got := HideSpan(tc.Span, attributes); got != tc.Expected {
			t.Errorf("%s: got %q, want %q", tc.Name, got, tc.Expected)
		}
	}
	for _, tc := range contract.Spans {
		// again: a provider with two exporters gives it the same span twice
		for range 2 {
			tc.Span.Name = HideSpan(tc.Span.Name, tc.Span.Attributes)
			if !reflect.DeepEqual(tc.Span, tc.Expected) {
				t.Errorf("%s: got %v, want %v", tc.Name, tc.Span, tc.Expected)
			}
		}
	}
	mongo := maps.Clone(otherMongoCommands)
	maps.Copy(mongo, onCollection)
	for _, list := range []struct {
		name string
		own  map[string]bool
		want []string
	}{
		{"redis_commands", redisCommands, contract.Redis},
		{"redis_modules", redisModules, contract.Modules},
		{"mongodb_commands", mongo, contract.Mongo},
		{"mongodb_on_collection", onCollection, contract.OnCollection},
	} {
		slices.Sort(list.want)
		if got := slices.Sorted(maps.Keys(list.own)); len(got) == 0 || !slices.Equal(got, list.want) {
			t.Errorf("%s is not the contract's: %v", list.name, got)
		}
	}
	for _, tc := range contract.Cost {
		if got, want := Hide(tc.Input.Text(1), tc.System, ""), tc.Expected.Text(1); got != want {
			t.Fatalf("%s: got %.80q…, want %.80q…", tc.Name, got, want)
		}
		t.Log(tc.Name)
		growth.Check(t, contract.Growth, tc.Input, func(text string) { Hide(text, tc.System, "") })
	}
}

func TestATokenInAQueryGoesWhole(t *testing.T) {
	attributes := map[string]any{"db.system.name": "postgresql", "db.statement": "select a from t where b = Bearer abcd-4932-efgh and c = 1"}
	HideSpan("select", attributes)
	if got := attributes["db.statement"]; got != "select a from t where b = Bearer [redacted] and c = ?" {
		t.Error(got)
	}
}

func TestANumberRightAfterAnUnusualSpace(t *testing.T) {
	if got := Hide("select a from t where b =\u00a0.5 and c = u.2fa", "postgresql", ""); got != "select a from t where b =\u00a0? and c = u.2fa" {
		t.Error(got)
	}
}

func TestWhatTheContractDoesNotSayOfAQuery(t *testing.T) {
	for _, tc := range [][3]string{
		{"", "", ""},
		// the end of the text in the middle of each piece
		{"postgresql", "select q'", "select ?"},
		{"postgresql", "select q'é1é' , é", "select ? , é"},
		{"postgresql", "a '1\\", "a ?"},
		{"postgresql", "$tag", "$tag"},
		{"mysql", "$$1$$ $7", "? $7"},
		{"postgresql", `E'a\' b', c`, "?, c"},
		{"", `'a\\', b`, "?, b"},
		{"", `[{"a": 1}]`, `[{"a": "?"}]`},
		{"", "/*/", "/*?"},
		{"", "a /**/ b", "a /*?*/ b"},
		{"", ".5 a", "? a"},
		{"", "$100 a", "$100 a"},
		{"", "\"a\"'7'", "\"a\"?"},
		{"", "q'<a>' 'b' c", "? ? c"},
		{"", "q'!a!' 'b' c", "? ? c"},
		{"", "nq'{a}' c", "? c"},
		{"", "\"a\" \"b\" c", "\"a\" \"b\" c"},
		{"", "a /* b /* c */", "a /*?*/"},
		{"mysql", "a --", "a -- ?"},
		{"mysql", "a --\u00a07", "a -- ?"},
		{"postgresql", "0x1e+5 1e+5 1e+", "?+? ? ?+"},
		{"postgresql", "select \"\" from users.2fa, 'a' u'b'", "select \"\" from users.2fa, ? u?"},
		{"elasticsearch", "'a", `"?"`},
		{"mongodb", "'a", "?"},
		{"mongodb", `{"a" : -.5}`, `{"a" : -"?"}`},
		{"mongodb", `{"a`, `{"?"`},
		{"REDIS", " get  ", "get"},
		{"redis", "", "?"},
		{"redis", "\u00a0get\u2003session:7", "get session:?"},
		{"redis", "json.set a:1 7\nXYZ", "json.set a:?"},
		{"redis", "json.set ?\nget ? ?", "json.set ?\nget ? ?"},
		{"redis", "json. 7", "?"},
		{"redis", "json." + strings.Repeat("a", 21), "?"},
		{"redis", "ana.set 7", "?"},
		{"mongodb", "", ""},
		{"mongodb", " db.users.find({_id: 7})", " db.users.find({_id: \"?\"})"},
		{"mongodb", "ana {n: 7}", "? {n: \"?\"}"},
		{"mongodb", "ana", "?"},
		{"mongodb", `{ "find" : 'users', "find": "ana"}`, `{ "find" : 'users', "find": "?"}`},
		{"mongodb", `{"find": users}`, `{"find": users}`},
		{"mongodb", `{"find": "us`, `{"find": "?"`},
		{"mongodb", `{"find": "a,b"}`, `{"find": "?"}`},
		{"mongodb", `{"ping": "users"}`, `{"ping": "?"}`},
		{"mongodb", `{x "find": "users"}`, `{x "find": "?"}`},
		{"postgresql", "#7 #tmp1 #7e+5", "#? #tmp1 #?"},
		{"redis", "get " + strings.Repeat("a", 41) + ":7", "get ?"},
		{"redis", strings.Repeat("a", 31) + " 7", "?"},
	} {
		if got := Hide(tc[1], tc[0], ""); got != tc[2] {
			t.Errorf("%s: %q became %q, want %q", tc[0], tc[1], got, tc[2])
		}
	}
	// what comes after the longest text that goes out is not read
	if got := Hide("7, "+strings.Repeat("name ", 100_000), "", ""); len(got) > maxOut+10 || !strings.HasPrefix(got, "?, name") {
		t.Errorf("%d bytes", len(got))
	}
	if got := Hide(strings.Repeat("'a',", 200_000), "", ""); len(got) > 2*maxOut+10 {
		t.Errorf("%d bytes", len(got))
	}
	// the span's name that is the start of the query, and the new attribute before the old one
	if got := HideSpan("select 7", map[string]any{"db.statement": "select 7 from t"}); got != "select ?" {
		t.Errorf("the name became %q", got)
	}
	// a word is only hidden where it is a whole one, and two attributes may say two operations
	twice := map[string]any{"db.system": "redis", "db.operation.name": "get ana", "db.operation": "Ana", "db.query.text": 7}
	if got := HideSpan("anas ANA ana_ ana", twice); got != "anas ? ana_ ?" || twice["db.operation.name"] != "get ?" || twice["db.operation"] != "?" {
		t.Errorf("the span became %q %v", got, twice)
	}
	attributes := map[string]any{"db.system.name": "mysql", "db.system": "postgresql", "db.statement": `select "a"`}
	if HideSpan("x", attributes); attributes["db.statement"] != "select ?" {
		t.Errorf("the query became %q", attributes["db.statement"])
	}
}
