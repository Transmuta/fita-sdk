package fita

// The flags through the whole client: the immediate answer, the variant in the logs and the errors, the exposure,
// Fita down, rejecting or answering something malformed, and the cohort answer.

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestFlagsAnswerRightAwayFallbackUntilTheRulesArriveAndThenTheRule(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("new-checkout", true)}; f.delay = 200 * time.Millisecond })
	c, _ := testClient(t, f, Options{})
	if c.Flag(bg, "new-checkout", false) {
		t.Fatal("before the rules, the fallback")
	}
	if !c.Ready(5 * time.Second) {
		t.Fatal("the rules did not arrive")
	}
	if !c.Flag(bg, "new-checkout", false) || c.Flag(bg, "does-not-exist", false) || !c.Flag(bg, "does-not-exist", true) {
		t.Fatal("after the rules, the rule; for a flag that does not exist, the fallback")
	}
	if got := f.at("/v1/flags/rules")[0]; got.Query != "env=production" || got.Headers.Get("authorization") != "Bearer "+testKey {
		t.Fatalf("the request for the rules: %+v", got)
	}
}

func TestOffFlagGivesItsFallbackAndVariantAndConfigComeRight(t *testing.T) {
	f := newFakeIngest(t)
	variants := map[string]any{
		"key": "color", "kind": "variants", "on": true, "fallback": "blue", "rest": "green",
		"variants": []any{map[string]any{"key": "blue", "value": "a"}, map[string]any{"key": "green", "value": "v"}},
		"rules":    []any{},
	}
	config := map[string]any{
		"key": "limit", "kind": "config", "on": true, "fallback": "low", "rest": "high",
		"variants": []any{map[string]any{"key": "low", "value": "10"}, map[string]any{"key": "high", "value": "500"}},
		"rules":    []any{},
	}
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("turned-off", false), variants, config} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	if c.Flag(bg, "turned-off", true) {
		t.Fatal("a flag that is off gives the variant of its own fallback (off), and not the code's fallback")
	}
	if got := c.Variant(bg, "color", "x"); got != "green" {
		t.Fatalf("variant: %q", got)
	}
	if got := c.Variant(bg, "limit", "x"); got != "500" {
		t.Fatalf("config: %q", got)
	}
	if got := c.Variant(bg, "nothing", "x"); got != "x" {
		t.Fatalf("without the flag: %q", got)
	}
}

func TestInsideWithUserTheVariantGoesInLogsAndErrorsAndExposureLeavesOncePerUser(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("new-checkout", true)} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	ctx := c.WithUser(bg, "u_4932")
	c.Flag(ctx, "new-checkout", false)
	c.Flag(ctx, "new-checkout", false)
	c.Flag(c.WithUser(bg, "u_other"), "new-checkout", false)
	c.Info(ctx, "charging", nil)
	c.CaptureError(ctx, errors.New("it fell over"), nil)
	c.Info(bg, "no user", nil)
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	if logs[0]["user_id"] != "u_4932" || logs[0]["flag.new-checkout"] != "on" {
		t.Fatalf("the user's log: %v", logs[0])
	}
	if _, has := logs[1]["user_id"]; has {
		t.Fatalf("the log without a user: %v", logs[1])
	}
	ev := f.at("/api/1/envelope/")[0].event(t)
	if ev["tags"].(map[string]any)["flag.new-checkout"] != "on" || ev["user"].(map[string]any)["id"] != "u_4932" {
		t.Fatalf("the error: %v", ev)
	}
	var exposures []map[string]any
	for _, e := range f.items(t, "/v1/events") {
		if e["type"] == "exposure" {
			exposures = append(exposures, e)
		}
	}
	if len(exposures) != 2 {
		t.Fatalf("one exposure per user: %v", exposures)
	}
	e := exposures[0]
	if e["flag"] != "new-checkout" || e["variant"] != "on" || e["person_id"] != "u_4932" || e["visitor_id"] != "u_4932" || e["session_id"] != "server" || e["env"] != "production" {
		t.Fatalf("the exposure: %v", e)
	}
}

func TestTheRuleThatDidNotChangeComesBackAs304ByTheETag(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("a", true)} })
	c, _ := testClient(t, f, Options{FlagsInterval: 30 * time.Millisecond})
	c.Ready(5 * time.Second)
	reqs := f.waitFor(t, "/v1/flags/rules", 3)
	if reqs[1].Headers.Get("if-none-match") != `"v1"` {
		t.Fatalf("If-None-Match is missing: %v", reqs[1].Headers)
	}
	if !c.Flag(bg, "a", false) {
		t.Fatal("a 304 keeps the rule")
	}
}

func TestReadyGivesUpOnTimeWhenFitaDoesNotAnswer(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.delay = 2 * time.Second })
	c, _ := testClient(t, f, Options{})
	started := time.Now()
	if c.Ready(100 * time.Millisecond) {
		t.Fatal("ready without rules")
	}
	if time.Since(started) > time.Second {
		t.Fatal("ready went past the timeout")
	}
}

func TestTheCohortRuleAsksTheAPI(t *testing.T) {
	f := newFakeIngest(t)
	flag := toggle("beta", true)
	flag["rules"] = []any{map[string]any{"who": map[string]any{"kind": "cohort", "value": "vip"}, "percent": 100, "split": map[string]any{"on": 100}}}
	f.set(func(f *fakeIngest) { f.rules = []any{flag} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	ctx := c.WithUser(bg, "u1")
	if c.Flag(ctx, "beta", false) {
		t.Fatal("until the cohort answer arrives, the cohort rule does not match")
	}
	r := f.waitFor(t, "/v1/flags", 1)[0]
	body := r.json(t).(map[string]any)
	if body["env"] != "production" || body["context"].(map[string]any)["id"] != "u1" {
		t.Fatalf("the question: %v", body)
	}
}

// rulesServer answers the rules with the status and the body the test chooses.
func rulesServer(t *testing.T, status int, body string) *config {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(status)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	return newConfig(Options{Key: testKey, Host: srv.URL}, func(string, string) {})
}

func TestTheWaitForTheRulesGrowsWhileFitaIsDown(t *testing.T) {
	for name, cfg := range map[string]*config{
		"Fita down":                  rulesServer(t, http.StatusServiceUnavailable, ""),
		"an answer that is not JSON": rulesServer(t, http.StatusOK, "<html>"),
		"no network":                 newConfig(Options{Key: testKey, Host: "http://127.0.0.1:1"}, func(string, string) {}),
	} {
		r := newFlagRules()
		for _, want := range []time.Duration{time.Second, 2 * time.Second, 4 * time.Second} {
			if got := r.fetch(cfg, nil); got != want {
				t.Fatalf("%s: waited %s, not %s", name, got, want)
			}
		}
		if r.wait(0) {
			t.Fatalf("%s: said that the rules arrived", name)
		}
		// a good answer resets the backoff
		if got := r.fetch(rulesServer(t, http.StatusOK, `{"flags":[]}`), nil); got < 27*time.Second || got > 33*time.Second {
			t.Fatalf("%s: the interval is 30 s, with 10%% either way: %s", name, got)
		}
		if got := r.failed(); got != time.Second {
			t.Fatalf("%s: the backoff starts again from 1 s: %s", name, got)
		}
	}
	r := newFlagRules()
	for range 20 {
		r.failed()
	}
	if got := r.failed(); got != maxBackoff {
		t.Fatalf("the cap of the backoff: %s", got)
	}
}

func TestTheRefusedRulesWarnAndWaitFiveMinutes(t *testing.T) {
	var warned []string
	got := newFlagRules().fetch(rulesServer(t, http.StatusUnauthorized, ""), func(_, message string) { warned = append(warned, message) })
	if got != 5*time.Minute || len(warned) != 1 || !strings.Contains(warned[0], "flags: the key was rejected") {
		t.Fatalf("waited %s, warned %v", got, warned)
	}
}

func TestTheLastRulesStayWhenFitaGoesDown(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("a", true)} })
	c, _ := testClient(t, f, Options{FlagsInterval: 20 * time.Millisecond})
	c.Ready(5 * time.Second)
	f.set(func(f *fakeIngest) { f.status["/v1/flags/rules"] = http.StatusBadGateway; f.received = nil })
	f.waitFor(t, "/v1/flags/rules", 1)
	if !c.Flag(bg, "a", false) {
		t.Fatal("with Fita down, the last rule stands")
	}
}

func TestAFlagWithAnUnknownShapeDoesNotTakeTheOthers(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) {
		f.rules = []any{"malformed", map[string]any{"key": "no-rules"}, toggle("good", true)}
	})
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	if !c.Flag(bg, "good", false) || !c.Flag(bg, "no-rules", true) {
		t.Fatal("the good one answers, and the malformed one gives the app's fallback")
	}
}

func TestAPanicInsideTheRulesDoesNotKillTheApp(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	c.rules = nil
	if got := c.fetchRules(); got != defaultFlagsInterval || !strings.Contains(out.String(), "internal error in the flags, the app goes on") {
		t.Fatalf("waited %s, warned %q", got, out.String())
	}
	if !c.Flag(bg, "x", true) || c.Variant(bg, "x", "blue") != "blue" {
		t.Fatal("with a defect in the SDK, the fallback")
	}
}

func cohortFlag() map[string]any {
	flag := toggle("beta", true)
	flag["rules"] = []any{map[string]any{"who": map[string]any{"kind": "cohort", "value": "vip"}, "percent": 100, "split": map[string]any{"on": 100}}}
	return flag
}

func TestTheAnswerOfTheCohortDecidesUntilItExpires(t *testing.T) {
	asked := make(chan struct{}, 10)
	answer := `{"flags":{"beta":{"variant":"on","value":"true"}}}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() { asked <- struct{}{} }()
		_, _ = w.Write([]byte(answer))
	}))
	defer srv.Close()
	cfg := newConfig(Options{Key: testKey, Host: srv.URL}, func(string, string) {})
	var a cohortAnswers
	who, key := map[string]any{"id": "u1"}, `{"id":"u1"}`
	if _, ok, known := a.decide(cfg, cohortFlag(), map[string]any{}); ok || !known || len(a.pending) != 0 {
		t.Fatal("without a user, there is nothing to ask")
	}
	if _, ok, known := a.decide(cfg, cohortFlag(), who); ok || known {
		t.Fatal("the question does not hold the app")
	}
	<-asked
	settle := func() {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for busy := true; busy; time.Sleep(time.Millisecond) {
			a.mu.Lock()
			busy = len(a.pending) > 0
			a.mu.Unlock()
			if time.Now().After(deadline) {
				t.Fatal("the question did not finish")
			}
		}
	}
	settle()
	if d, ok, known := a.decide(cfg, cohortFlag(), who); !ok || !known || d != (decision{Variant: "on", Value: "true"}) {
		t.Fatalf("the answer: %+v %v", d, ok)
	}
	if len(asked) != 0 {
		t.Fatal("the answer is valid for 60 s, without asking again")
	}
	// once expired, it still stands while the next one does not arrive
	a.mu.Lock()
	a.answers[key] = cohortAnswer{at: time.Now().Add(-2 * cohortTTL), flags: a.answers[key].flags}
	a.mu.Unlock()
	if _, ok, _ := a.decide(cfg, cohortFlag(), who); !ok {
		t.Fatal("the expired answer disappeared")
	}
	<-asked
	settle()
	// a flag the api does not know decides without the cohort
	if _, ok, _ := a.decide(cfg, toggle("other", true), who); ok {
		t.Fatal("made up an answer")
	}
}

func TestTheCohortQuestionThatFailsIsAskedAgainAndHasACap(t *testing.T) {
	for _, cfg := range []*config{rulesServer(t, http.StatusInternalServerError, "{}"), rulesServer(t, http.StatusOK, "malformed")} {
		a := cohortAnswers{pending: map[string]bool{"u1": true}}
		a.fetch(cfg, "u1", nil)
		if len(a.answers) != 0 || len(a.pending) != 0 {
			t.Fatalf("left %v, waiting for %v", a.answers, a.pending)
		}
		if _, ask := a.lookup("u1", true); !ask {
			t.Fatal("the next lookup asks again")
		}
		if _, ask := a.lookup("u1", true); ask {
			t.Fatal("one question at a time for the same user")
		}
	}
	full := cohortAnswers{pending: map[string]bool{}}
	for i := range maxCohortRequests {
		full.pending[strings.Repeat("x", i+1)] = true
	}
	if _, ask := full.lookup("u1", true); ask {
		t.Fatal("went past the cap of questions at the same time")
	}
}

func TestTheExposureGoesAgainAfterADay(t *testing.T) {
	var e exposures
	if !e.first("a", "u1", "on") || e.first("a", "u1", "on") || !e.first("a", "u2", "on") || !e.first("b", "u1", "on") || !e.first("a", "u1", "off") {
		t.Fatal("once per flag, user and variant")
	}
	e.at["a\x00u1\x00on"] = time.Now().Add(-exposureTTL)
	if !e.first("a", "u1", "on") {
		t.Fatal("the next day, it goes again")
	}
}

func TestTheRulesAreDecidedTheSameWithStrangeValues(t *testing.T) {
	rule := func(who any) map[string]any {
		flag := toggle("a", true)
		flag["rules"] = []any{"malformed", map[string]any{"who": who, "percent": rulePercent, "split": map[string]any{"on": rulePercent}}}
		return flag
	}
	person := map[string]any{"id": "u1", "properties": map[string]any{"plan": "pro"}}
	for name, tc := range map[string]struct {
		who  any
		want string
	}{
		"without who":                      {nil, "off"},
		"a kind the SDK does not know":     {map[string]any{"kind": "full-moon", "value": "x"}, "off"},
		"a property without the operation": {map[string]any{"kind": "property", "prop": "plan", "value": "pro"}, "off"},
		"a property":                       {map[string]any{"kind": "property", "prop": "plan", "op": "=", "value": "pro"}, "on"},
		"a single cohort":                  {map[string]any{"kind": "cohort", "value": "vip"}, "off"},
	} {
		if got := evaluate(rule(tc.who), person).Variant; got != tc.want {
			t.Errorf("%s: %s", name, got)
		}
	}
	if got := evaluate(rule(map[string]any{"kind": "cohort", "value": "vip"}), map[string]any{"cohorts": "vip"}).Variant; got != "on" {
		t.Errorf("the cohort in the context: %s", got)
	}
}

// the number in the rules arrives as the JSON wrote it
var rulePercent = json.Number("100")

// An app that is ending does not change its behavior halfway: the flag goes on with what the SDK already knows,
// without network, without exposure and without a warning.
func TestAfterTheCloseTheFlagAnswersWithTheLastRulesWithoutTheNetwork(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("shipping", true), cohortFlag()} })
	c, out := testClient(t, f, Options{Release: "v1"})
	c.Ready(5 * time.Second)
	// for Ana, Fita already answered, and the answer has expired
	c.cohorts.answers = map[string]cohortAnswer{`{"id":"ana"}`: {
		at: time.Now().Add(-2 * cohortTTL), flags: map[string]any{"beta": map[string]any{"variant": "on", "value": "true"}},
	}}
	c.Close(2 * time.Second)
	asked := len(f.at("/v1/flags")) + len(f.at("/v1/flags/rules")) + len(f.at("/v1/events"))
	ana, bia := c.WithUser(bg, "ana"), c.WithUser(bg, "bia")
	if !c.Flag(ana, "shipping", false) || c.Variant(ana, "shipping", "x") != "on" {
		t.Fatal("the last rules stand")
	}
	if !c.Flag(ana, "beta", false) {
		t.Fatal("the last cohort answer stands")
	}
	if want := evaluate(cohortFlag(), map[string]any{"id": "bia"}).Variant; c.Variant(bia, "beta", "x") != want {
		t.Fatalf("without an answer, the user is not in the cohort: want %q", want)
	}
	if c.Variant(ana, "does-not-exist", "x") != "x" {
		t.Fatal("without the rule, the fallback")
	}
	time.Sleep(50 * time.Millisecond)
	if n := len(f.at("/v1/flags")) + len(f.at("/v1/flags/rules")) + len(f.at("/v1/events")); n != asked {
		t.Fatalf("asked Fita after Close: %d extra requests", n-asked)
	}
	if out.String() != "" {
		t.Fatalf("one warning: %s", out.String())
	}
}
