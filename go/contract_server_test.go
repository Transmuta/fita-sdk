package fita

// The rest of the contract: what a server SDK does with the user, the requests and what it sends.

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func whole(v any) int {
	n, _ := v.(json.Number)
	i, _ := n.Int64()
	return int(i)
}

func str(v any) string { s, _ := v.(string); return s }

// textsAndPatterns splits a list of the contract, where an expression comes as {"regex": "..."}.
func textsAndPatterns(v any) (texts []string, patterns []*regexp.Regexp) {
	items, _ := v.([]any)
	for _, item := range items {
		switch x := item.(type) {
		case string:
			texts = append(texts, x)
		case map[string]any:
			patterns = append(patterns, regexp.MustCompile(str(x["regex"])))
		default:
			patterns = append(patterns, nil) // the only thing in the list that Go lets be wrong
		}
	}
	return texts, patterns
}

func quiet(string, string) {}

func traitsOf(v any) Traits {
	m, _ := v.(map[string]any)
	properties, _ := m["properties"].(map[string]any)
	out := Fields{}
	for name, value := range properties {
		if n, ok := value.(json.Number); ok {
			value, _ = n.Float64()
		}
		out[name] = value
	}
	return Traits{Email: str(m["email"]), Company: str(m["company"]), Device: str(m["device"]), Properties: out}
}

func TestContractPerson(t *testing.T) {
	c := contract(t, "person.json")
	for _, tc := range list(c["contexts"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			if got := flagContext(str(tc["id"]), readTraits(traitsOf(tc["traits"])), str(tc["request_device"])); !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["ids"]) {
		t.Run("id: "+str(tc["name"]), func(t *testing.T) {
			// an id that is a number becomes text by the hands of the app, which writes nil as <nil>
			if got := personID(fmt.Sprint(tc["id"])); got != str(tc["expected"]) {
				t.Fatalf("got %q, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["kept"]) {
		t.Run("kept: "+str(tc["name"]), func(t *testing.T) {
			keep, _ := textsAndPatterns(tc["keep_properties"])
			if got := keptTraits(readTraits(traitsOf(tc["traits"])), keepNames(keep)); !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
}

func TestContractDevices(t *testing.T) {
	for _, tc := range list(contract(t, "devices.json")["cases"]) {
		if got := deviceOf(str(tc["user_agent"])); got != str(tc["expected"]) {
			t.Errorf("%s: got %q, want %v", str(tc["user_agent"]), got, tc["expected"])
		}
	}
}

func TestContractBurst(t *testing.T) {
	c := contract(t, "burst.json")
	standard := c["default"].(map[string]any)
	if max, period := burstLimits(Burst{}, quiet); max != whole(standard["max"]) || period.Milliseconds() != int64(whole(standard["period_ms"])) {
		t.Fatalf("the default: %d per %s", max, period)
	}
	for _, tc := range list(c["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			limits := tc["limits"].(map[string]any)
			b := burst{max: whole(limits["max"]), period: time.Duration(whole(limits["period_ms"])) * time.Millisecond}
			levels, _ := tc["levels"].([]any)
			kept, summaries := []int{}, []map[string]any{}
			said := func(before any, n int) {
				if n > 0 {
					summaries = append(summaries, map[string]any{"before": before, "dropped": n})
				}
			}
			start, flushed := time.Now(), tc["flush_at"] == nil
			for i, at := range tc["logs"].([]any) {
				if !flushed && whole(at) > whole(tc["flush_at"]) {
					flushed = true
					said("flush", b.drain())
				}
				high := i < len(levels) && (levels[i] == "warn" || levels[i] == "error")
				keep, dropped := b.admit(start.Add(time.Duration(whole(at))*time.Millisecond), high)
				said(i, dropped)
				if keep {
					kept = append(kept, i)
				}
			}
			if !flushed {
				said("flush", b.drain())
			}
			if !sameJSON(t, kept, tc["kept"]) || !sameJSON(t, summaries, tc["summaries"]) {
				t.Fatalf("kept %v and said %v", kept, summaries)
			}
		})
	}
}

func TestContractBreadcrumbs(t *testing.T) {
	c := contract(t, "breadcrumbs.json")
	if maxCrumbs != whole(c["max"]) || maxCrumbText != whole(c["message_max"]) || !sameJSON(t, crumbLevel, c["levels"]) || !sameJSON(t, secretHosts, c["secret_hosts"]) {
		t.Fatal("the caps, the levels or the hosts are not the contract's")
	}
	for _, tc := range list(c["urls"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			if got := cleanAddress(str(tc["input"]), false); got != tc["expected"] {
				t.Errorf("got %q, want %v", got, tc["expected"])
			}
			if got := cleanAddress(str(tc["input"]), true); got != tc["full"] {
				t.Errorf("whole: got %q, want %v", got, tc["full"])
			}
		})
	}
}

func TestContractIgnoreErrors(t *testing.T) {
	for _, tc := range list(contract(t, "ignore_errors.json")["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			e := tc["error"].(map[string]any)
			texts, patterns := textsAndPatterns(tc["patterns"])
			if got := readIgnoreErrors(texts, patterns, quiet).matches(str(e["type"]), str(e["message"])); got != tc["ignored"] {
				t.Fatalf("got %v, want %v", got, tc["ignored"])
			}
		})
	}
}

func TestContractTargets(t *testing.T) {
	c := contract(t, "targets.json")
	for _, tc := range list(c["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			texts, patterns := textsAndPatterns(tc["targets"])
			if got := isTarget(str(tc["url"]), readTargets("", texts, patterns, quiet)); got != tc["expected"] {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["env"]) {
		t.Run("env: "+str(tc["name"]), func(t *testing.T) {
			texts, patterns := textsAndPatterns(tc["code"])
			warned, got := false, []string{}
			for _, target := range readTargets(str(tc["env"]), texts, patterns, func(string, string) { warned = true }) {
				got = append(got, target.text)
			}
			if want, _ := tc["warns"].(bool); !sameJSON(t, got, tc["expected"]) || warned != want {
				t.Fatalf("got %v, and warned %v", got, warned)
			}
		})
	}
}

func TestContractRoutine(t *testing.T) {
	c := contract(t, "routine.json")
	if !sameJSON(t, defaultIgnoredPaths, c["default_paths"]) {
		t.Fatal("the default list is not the contract's")
	}
	for _, tc := range list(c["env"]) {
		if got := splitList(str(tc["value"])); !sameJSON(t, append([]string{}, got...), tc["expected"]) {
			t.Errorf("%q: got %v", tc["value"], got)
		}
	}
	for _, tc := range list(c["cases"]) {
		extra, _ := textsAndPatterns(tc["extra"])
		keep, _ := tc["routine"].(bool)
		if got := isIgnoredPath(str(tc["path"]), ignoredPaths(extra, keep)); got != tc["expected"] {
			t.Errorf("%v: %v: got %v", tc["path"], tc["note"], got)
		}
	}
}

func TestContractStaticAssets(t *testing.T) {
	c := contract(t, "static-assets.json")
	for _, tc := range list(c["cases"]) {
		keep := tc["ignore_static_assets"] == false
		cfg := newConfig(Options{Key: testKey, TraceStaticAssets: keep, TraceRoutine: true}, quiet)
		if got := cfg.skipsRequest(str(tc["method"]), str(tc["path"])); got != tc["expected"] {
			t.Errorf("%v %v: %v: got %v", tc["method"], tc["path"], tc["note"], got)
		}
	}
	for _, extension := range c["extensions"].([]any) {
		if !isStaticAsset("GET", "/x."+str(extension)) {
			t.Errorf("the extension %v", extension)
		}
	}
	for _, tc := range list(c["env"]) {
		on, ok := readSwitch("X", str(tc["value"]), quiet)
		if tc["expected"] == nil && ok || tc["expected"] != nil && (!ok || on != tc["expected"]) {
			t.Errorf("%q: %v: got %v, %v", tc["value"], tc["note"], on, ok)
		}
	}
}

func TestContractLogLines(t *testing.T) {
	c := contract(t, "log-lines.json")
	names := c["names"].(map[string]any)
	if maxLineBytes != whole(c["max_bytes"]) || !sameJSON(t, messageNames, names["message"]) || !sameJSON(t, levelNames, names["level"]) ||
		!sameJSON(t, timeNames, names["time"]) || !sameJSON(t, levelOfName, names["levels"]) {
		t.Fatal("the names or the cap are not the contract's")
	}
	for _, tc := range list(c["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			line, level := str(tc["line"]), str(tc["level"])
			read, ok := readLogLine(line, level)
			got := map[string]any{"message": read.message, "level": read.level, "fields": clean(read.fields)}
			if !ok {
				got = map[string]any{"message": line, "level": level, "fields": nil}
			}
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
}

// driverError has the fields as the drivers name them.
type driverError struct {
	Code, Table, ConstraintName, Status any
	Detail, SQL, Query, Config          any
	cause                               error
}

func (e *driverError) Error() string { return "the query failed" }
func (e *driverError) Unwrap() error { return e.cause }

func TestContractErrorDetails(t *testing.T) {
	c := contract(t, "error_details.json")
	if maxDetailText != whole(c["max_text"]) || maxDetailErrors != whole(c["max_errors"]) || maxValues != whole(c["max_errors"]) {
		t.Fatal("the caps are not the contract's")
	}
	for _, d := range detailFields {
		if !slices.Contains(c["names"].([]any), any(d.name)) {
			t.Errorf("%s is not in the contract's list", d.name)
		}
	}
	for _, tc := range list(c["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			var err error
			links := list(tc["chain"])
			for i := len(links) - 1; i >= 0; i-- {
				e := links[i]
				if e["address"] != nil { // in Go they come from the net package
					err = &net.OpError{Op: "dial", Net: "tcp", Err: syscall.Errno(whole(e["errno"])), Addr: &net.TCPAddr{IP: net.ParseIP(str(e["address"])), Port: whole(e["port"])}}
					continue
				}
				err = &driverError{Code: e["code"], Table: e["table"], ConstraintName: e["constraint"], Status: e["status"], Detail: e["detail"], SQL: e["sql"], Query: e["query"], Config: e["config"], cause: err}
			}
			got := map[string]any{}
			for name, value := range errorDetails(err) {
				got["error."+name] = value
			}
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["groups"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			group := errorGroup{message: str(tc["message"])}
			for _, m := range tc["errors"].([]any) {
				group.errors = append(group.errors, errors.New(str(m)))
			}
			got := []any{}
			for _, v := range makePolicy(RedactOptions{}).exceptionValues(group, nil) {
				got = append(got, v["value"])
			}
			if !sameJSON(t, got, tc["expected"]) {
				t.Fatalf("got %v, want %v", got, tc["expected"])
			}
		})
	}
}

// errorGroup is a group with a message of its own, or none.
type errorGroup struct {
	message string
	errors  []error
}

func (g errorGroup) Error() string   { return g.message }
func (g errorGroup) Unwrap() []error { return g.errors }

func TestContractHeartbeats(t *testing.T) {
	c := contract(t, "heartbeats.json")
	if maxSlug != whole(c["max_slug"]) {
		t.Fatal("the longest slug is not the contract's")
	}
	for _, tc := range list(c["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			f := newFakeIngest(t)
			client, out := testClient(t, f, Options{Env: "staging", Release: "v7"})
			var options []HeartbeatOption
			if tc["status"] == "error" {
				options = append(options, Failed)
			}
			if tc["duration_ms"] != nil {
				ms, _ := tc["duration_ms"].(json.Number).Float64()
				options = append(options, Took(time.Duration(ms*float64(time.Millisecond))))
			}
			client.Heartbeat(str(tc["slug"]), options...)
			client.Flush(2 * time.Second)
			got := f.at("/api/1/envelope/")
			if tc["expected"] == nil {
				if len(got) != 0 || !strings.Contains(out.String(), "the heartbeat's slug") {
					t.Fatalf("sent %d, and warned %q", len(got), out.String())
				}
				return
			}
			lines := strings.Split(strings.TrimSpace(string(got[0].Body)), "\n")
			if len(lines) != 3 || lines[1] != `{"type":"check_in"}` {
				t.Fatalf("the envelope: %q", lines)
			}
			body := decodeJSON(t, []byte(lines[2])).(map[string]any)
			if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(str(body["check_in_id"])) || body["environment"] != "staging" || body["release"] != "v7" {
				t.Fatalf("the body: %v", body)
			}
			for _, extra := range []string{"check_in_id", "environment", "release"} {
				delete(body, extra)
			}
			if !sameJSON(t, body, tc["expected"]) {
				t.Fatalf("got %v, want %v", body, tc["expected"])
			}
		})
	}
}

func TestContractFlagRules(t *testing.T) {
	for _, tc := range list(contract(t, "flag_rules.json")["cases"]) {
		t.Run(str(tc["name"]), func(t *testing.T) {
			body, _ := dumps(tc["body"])
			rules, problem := parseRules(body)
			want, _ := tc["expected"].(map[string]any)["keys"].([]any)
			if refused := tc["expected"].(map[string]any)["keys"] == nil; refused != (problem == rulesUnknown) {
				t.Fatalf("refused: %v", problem)
			}
			if len(rules) != len(want) {
				t.Fatalf("got %v, want %v", rules, want)
			}
			for _, key := range want {
				if rules[str(key)] == nil {
					t.Fatalf("%v is missing", key)
				}
			}
		})
	}
}

func TestContractSending(t *testing.T) {
	c := contract(t, "sending.json")
	if errorsAtOnce != whole(c["errors_at_once"]) {
		t.Fatal("how many errors go at once is not the contract's")
	}
	tc := c["case"].(map[string]any)
	var arrived atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/envelope/") {
			time.Sleep(time.Duration(whole(tc["answer_ms"])) * time.Millisecond)
			arrived.Add(1)
		}
	}))
	defer srv.Close()
	client, _ := testClient(t, nil, Options{Host: srv.URL})
	for i := range whole(tc["errors"]) {
		client.CaptureError(bg, fmt.Errorf("error %d", i), nil)
	}
	started := time.Now()
	client.Close(10 * time.Second)
	if took := time.Since(started); int(arrived.Load()) != whole(tc["errors"]) || took > time.Duration(whole(tc["within_ms"]))*time.Millisecond {
		t.Fatalf("%d arrived in %s", arrived.Load(), took)
	}
}

// Every file of contract/ that is a server's has a test that reads it.
func TestNoFileOfTheContractWasLeftOut(t *testing.T) {
	contract(t, "flags.json")
	files, err := os.ReadDir("../contract")
	if err != nil {
		t.Fatal(err)
	}
	var tests strings.Builder
	for _, name := range []string{"contract_test.go", "contract_server_test.go", "metrics_contract_test.go", "text_contract_test.go", "driver_text_test.go", "query_mongo_test.go", "tracing/sampling_test.go"} {
		raw, _ := os.ReadFile(name)
		tests.Write(raw)
	}
	// the browser's, and the phones'
	others := map[string]bool{"browser.json": true, "device_spans.json": true, "device_replay.json": true}
	for _, f := range files {
		if name := f.Name(); strings.HasSuffix(name, ".json") && !others[name] && !strings.Contains(tests.String(), `"`+name+`"`) {
			t.Errorf("no test reads %s", name)
		}
	}
}
