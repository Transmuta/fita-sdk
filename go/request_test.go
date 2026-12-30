package fita

// What goes with everything inside a request: the fields, the steps, the route and the device. And, above all, what
// does not pass from one request to another.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const iPhone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Mobile/15E148 Safari/604.1"

// received is the ctx of a request that arrived, as fitahttp opens it.
func receivedRequest(route, userAgent string) context.Context {
	r := httptest.NewRequest(http.MethodPost, "/orders/88231?token=x", nil)
	r.Header.Set("User-Agent", userAgent)
	return openRequest(bg, newRequestOf(r, func() string { return route }))
}

func eventsOf(t *testing.T, f *fakeIngest, n int) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, r := range f.waitFor(t, "/api/1/envelope/", n) {
		out = append(out, r.event(t))
	}
	return out
}

func steps(ev map[string]any) []map[string]any {
	crumbs, ok := ev["breadcrumbs"].(map[string]any)
	if !ok {
		return nil
	}
	return list(crumbs["values"])
}

func TestTheFieldsOfWithFieldsGoInTheLogsAndTheErrorsInside(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	outer := c.WithFields(bg, Fields{"order": 1, "tenant": "x"})
	inner := c.WithFields(outer, Fields{"order": 2})
	c.Info(outer, "outer", nil)
	c.Info(inner, "inner", Fields{"tenant": "of the call"})
	c.Info(bg, "outside", nil)
	c.CaptureError(inner, errors.New("x"), Fields{"tenant": "of the call"})
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	if fmt.Sprintf("%v %v, %v %v, %v", logs[0]["order"], logs[0]["tenant"], logs[1]["order"], logs[1]["tenant"], logs[2]["order"]) != "1 x, 2 of the call, <nil>" {
		t.Fatalf("the logs: %v", logs)
	}
	if extra := eventsOf(t, f, 1)[0]["extra"].(map[string]any); fmt.Sprintf("%v %v", extra["order"], extra["tenant"]) != "2 of the call" {
		t.Fatalf("the error: %v", extra)
	}
}

func TestTheErrorTakesTheStepsAndTheRouteOfItsRequest(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{LogLevel: "info"})
	ctx := receivedRequest("/orders/{id}", iPhone)
	c.Debug(ctx, "below the level", nil)
	c.Warn(ctx, "the stock\nis   low, card 4111 1111 1111 1111", Fields{"secret": 1})
	inside := c.WithFields(c.WithUser(ctx, "ana"), Fields{"order": 7})
	c.Info(inside, strings.Repeat("x", 400), nil)
	contextFrom(inside).step(callStep("GET", "https://api.shop.com/x", 502))
	c.CaptureError(ctx, errors.New("x"), nil)
	c.Flush(2 * time.Second)
	ev := eventsOf(t, f, 1)[0]
	if r := ev["request"].(map[string]any); r["method"] != "POST" || r["url"] != "/orders/{id}" {
		t.Fatalf("the request: %v", r)
	}
	got := steps(ev)
	if len(got) != 3 || got[0]["message"] != "the stock is low, card [redacted]" || got[0]["level"] != "warning" || got[0]["category"] != "log" || got[0]["secret"] != nil {
		t.Fatalf("the steps: %v", got)
	}
	if m := str(got[1]["message"]); len([]rune(m)) != maxCrumbText || !strings.HasSuffix(m, "…") {
		t.Fatalf("the long message: %d", len(m))
	}
	if data := got[2]["data"].(map[string]any); got[2]["type"] != "http" || data["status_code"] != json.Number("502") || data["url"] != "https://api.shop.com/x" {
		t.Fatalf("the call: %v", got[2])
	}
	if _, err := got[0]["timestamp"].(json.Number).Float64(); err != nil {
		t.Fatalf("the time: %v", got[0])
	}
}

func TestTheTrailKeepsTheLastFiftyInOrder(t *testing.T) {
	var tr trail
	for i := range maxCrumbs + 7 {
		tr.add(makePolicy(RedactOptions{}).logStep("info", fmt.Sprint(i), ""))
	}
	got := tr.values()
	if len(got) != maxCrumbs || got[0].(map[string]any)["message"] != "7" || got[maxCrumbs-1].(map[string]any)["message"] != "56" {
		t.Fatalf("%d steps, from %v to %v", len(got), got[0], got[len(got)-1])
	}
}

func TestWithoutBreadcrumbsAndOutsideARequestTheErrorGoesWithoutSteps(t *testing.T) {
	f := newFakeIngest(t)
	off, _ := testClient(t, f, Options{Breadcrumbs: Breadcrumbs{Disabled: true}})
	ctx := receivedRequest("/x", "")
	off.Info(ctx, "a", nil)
	off.CaptureError(ctx, errors.New("off"), nil)
	on, _ := testClient(t, f, Options{})
	on.Info(bg, "a", nil)
	on.CaptureError(bg, errors.New("outside"), nil)
	for _, c := range []*Client{off, on} {
		c.Flush(2 * time.Second)
	}
	for _, ev := range eventsOf(t, f, 2) {
		if ev["breadcrumbs"] != nil {
			t.Fatalf("the steps: %v", ev)
		}
	}
}

func TestAJobWithAUserHasStepsOfItsOwn(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	for _, id := range []string{"ana", "bia"} {
		ctx := c.WithUser(bg, id)
		c.Info(ctx, "job of "+id, nil)
		c.CaptureError(ctx, errors.New(id), nil)
	}
	c.Flush(2 * time.Second)
	for _, ev := range eventsOf(t, f, 2) {
		if got, id := steps(ev), ev["user"].(map[string]any)["id"]; len(got) != 1 || got[0]["message"] != "job of "+str(id) {
			t.Fatalf("the steps of %v: %v", id, got)
		}
	}
}

// The panic is caught by the middleware, which only has the ctx of the outside.
func TestThePanicGoesWithTheFieldsAndTheStepsOfTheInside(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	ctx := c.WithFields(bg, Fields{"region": "sp"})
	ctx = openRequest(ctx, &request{method: "GET"})
	inside := c.WithFields(c.WithUser(ctx, "ana", Traits{Email: "ana@example.com"}), Fields{"order": 7})
	c.Info(inside, "charging", nil)
	c.capturePanic(ctx, "boom", "http")
	c.CaptureError(ctx, errors.New("handled"), nil)
	c.Flush(2 * time.Second)
	byValue := map[any]map[string]any{}
	for _, ev := range eventsOf(t, f, 2) {
		byValue[lastValue(t, ev)["value"]] = ev
	}
	panicked := byValue["boom"]
	extra := panicked["extra"].(map[string]any)
	if extra["order"] != json.Number("7") || extra["region"] != "sp" || len(steps(panicked)) != 1 || panicked["user"].(map[string]any)["email"] != "ana@example.com" {
		t.Fatalf("the panic: %v", panicked)
	}
	// who has the ctx says which fields it wants
	if extra := byValue["handled"]["extra"].(map[string]any); extra["order"] != nil || extra["region"] != "sp" {
		t.Fatalf("the handled one: %v", extra)
	}
}

// http.Server.BaseContext may already have a user and fields; the requests under it do not mix all the same.
func TestTheRequestsUnderTheSameContextDoNotMix(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Burst: Burst{Disabled: true}})
	base := c.WithFields(c.WithUser(bg, "service"), Fields{"zone": "a"})
	var wg sync.WaitGroup
	for i := range 50 {
		wg.Go(func() {
			ctx := openRequest(base, &request{})
			if id, _ := scopeFrom(ctx).person(); id != "service" {
				t.Errorf("the server's user: %q", id)
			}
			id := fmt.Sprintf("u%d", i)
			ctx = c.WithFields(c.WithUser(ctx, id), Fields{"n": id})
			for range 3 {
				c.Info(ctx, "step of "+id, nil)
			}
			c.CaptureError(ctx, fmt.Errorf("error of %s", id), nil)
		})
	}
	wg.Wait()
	c.Flush(5 * time.Second)
	for _, ev := range eventsOf(t, f, 50) {
		id := str(ev["user"].(map[string]any)["id"])
		if extra := ev["extra"].(map[string]any); extra["n"] != id || extra["zone"] != "a" || lastValue(t, ev)["value"] != "error of "+id {
			t.Fatalf("of %s: %v", id, ev)
		}
		got := steps(ev)
		if len(got) != 3 {
			t.Fatalf("%s has %d steps", id, len(got))
		}
		for _, s := range got {
			if s["message"] != "step of "+id {
				t.Fatalf("a step of another one in %s: %v", id, s)
			}
		}
	}
	if id, _ := scopeFrom(base).person(); id != "service" || len(contextFrom(base).trail.values()) != 0 {
		t.Fatal("something went up to the server's context")
	}
}

func TestTheRouteIsTheInnermostThatIsKnownAndADefectInItIsNotTheApps(t *testing.T) {
	r := &request{routes: []func() string{func() string { return "/outer/" }}}
	r.join(&request{routes: []func() string{func() string { return "/orders/{id}" }}, method: "GET", device: "mobile"})
	r.join(&request{routes: []func() string{func() string { return "" }, func() string { panic("x") }}, method: "other"})
	if r.route() != "/orders/{id}" || r.method != "GET" || r.device != "mobile" {
		t.Fatalf("the request: %q %q %q", r.route(), r.method, r.device)
	}
}

func TestTheTrackedEventHasTheRouteAsItsPage(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Track(c.WithUser(receivedRequest("/orders/{id}", ""), "ana"), "bought", nil)
	c.Track(c.WithUser(bg, "ana"), "job", nil)
	c.Flush(2 * time.Second)
	if got := f.items(t, "/v1/events"); got[0]["path"] != "/orders/{id}" || got[1]["path"] != nil {
		t.Fatalf("the events: %v", got)
	}
}

// onlyFor is a flag that is on for who matches, and off for the rest.
func onlyFor(key string, who map[string]any) map[string]any {
	flag := toggle(key, true)
	flag["rules"] = []any{map[string]any{"who": who, "percent": 100, "split": map[string]any{"on": 100}}}
	return flag
}

func TestTheFlagsReadTheTraitsAndTheDeviceOfTheRequest(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) {
		f.rules = []any{
			onlyFor("plan", map[string]any{"kind": "property", "prop": "plan", "op": "=", "value": "pro"}),
			onlyFor("seats", map[string]any{"kind": "property", "prop": "seats", "op": "=", "value": "5"}),
			onlyFor("phone", map[string]any{"kind": "device", "value": "mobile"}),
			onlyFor("company", map[string]any{"kind": "company", "value": "Shop X"}),
		}
	})
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	type plan string
	pro := plan("pro")
	ctx := receivedRequest("/x", iPhone)
	ana := c.WithUser(ctx, "ana", Traits{Company: "Shop X", Properties: Fields{"plan": &pro, "seats": uint8(5), "list": []int{1}}})
	for _, flag := range []string{"plan", "seats", "phone", "company"} {
		if !c.Flag(ana, flag, false) {
			t.Errorf("%s: off for ana", flag)
		}
		if c.Flag(c.WithUser(bg, "bia"), flag, false) {
			t.Errorf("%s: on for bia", flag)
		}
	}
	if c.Flag(c.WithUser(ctx, "ana", Traits{Device: "app"}), "phone", false) {
		t.Error("the device the app says wins")
	}
	// Identify adds to what WithUser said, and the same user inside keeps it
	c.Identify(ana, "ana", Traits{Properties: Fields{"seats": 1}})
	if again := c.WithUser(ana, "ana"); c.Flag(again, "seats", true) || !c.Flag(again, "plan", false) {
		t.Error("the properties did not join")
	}
	if c.Flag(c.WithUser(ana, "bia"), "plan", false) {
		t.Error("another user took ana's plan")
	}
}

func TestIdentifySendsOnlyThePropertiesTheAppKeeps(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{KeepProperties: []string{" plan ", ""}})
	c.Identify(bg, "ana", Traits{Name: "Ana", Email: "ana@example.com", Device: "app", Properties: Fields{"plan": "pro", "phone": "11 99999-0000"}})
	c.Identify(bg, "<nil>", Traits{Email: "x@example.com"})
	c.Flush(2 * time.Second)
	got := f.items(t, "/v1/events")
	if len(got) != 1 || !sameJSON(t, got[0]["traits"], map[string]any{"email": "ana@example.com", "properties": map[string]any{"plan": "pro"}}) {
		t.Fatalf("the events: %v", got)
	}
	if !strings.Contains(out.String(), "Identify needs the user's id: nothing was sent.") {
		t.Fatalf("the warning: %q", out.String())
	}
}

func TestNobodyIsNotAUser(t *testing.T) {
	c := newClient()
	var session *struct{ ID *string }
	for _, id := range []string{"", " ", "null", fmt.Sprint(session)} {
		if ctx := c.WithUser(bg, id, Traits{Email: "x@example.com"}); ctx != bg {
			t.Errorf("%q became a user", id)
		}
	}
}
