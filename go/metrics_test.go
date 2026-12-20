package fita

// The metrics through the whole client: what goes out to /v1/metrics, when it goes out, what does not and how much
// a call costs.

import (
	"errors"
	"fmt"
	"math"
	"net/http"
	"os"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"fita.sh/go/internal/hook"
	"fita.sh/go/internal/testingest"
)

const durationName = "http.server.request.duration"

func (f *fakeIngest) points(t *testing.T) []testingest.Point {
	t.Helper()
	var out []testingest.Point
	for _, r := range f.at("/v1/metrics") {
		out = append(out, testingest.ParsePoints(r.Body)...)
	}
	return out
}

func pointNames(points []testingest.Point) []string {
	out := []string{}
	for _, p := range points {
		if !slices.Contains(out, p.Name) {
			out = append(out, p.Name)
		}
	}
	slices.Sort(out)
	return out
}

func TestAThousandCallsBecomeOnePointInDeltaWithTheServiceAndTheKeyInTheHeader(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Service: "shop", Release: "2.14.1"})
	before := time.Now()
	var wg sync.WaitGroup
	for range 10 {
		wg.Go(func() {
			for range 100 {
				c.Metric("orders", 1, Labels{"gateway": "pix"}, Counter)
			}
		})
	}
	wg.Wait()
	if !c.Flush(2 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	if got := f.at("/v1/metrics"); len(got) != 1 || got[0].Headers.Get("authorization") != "Bearer "+testKey {
		t.Fatalf("expected one request, with the key in the header: %v", got)
	}
	points := f.points(t)
	if len(points) != 1 {
		t.Fatalf("expected one point: %+v", points)
	}
	p := points[0]
	if p.Name != "orders" || p.Kind != "sum" || p.Value != 1000 || p.Temporality != 1 || !p.Monotonic || p.Labels["gateway"] != "pix" || len(p.Labels) != 1 {
		t.Fatalf("the point: %+v", p)
	}
	host, _ := os.Hostname()
	for k, want := range map[string]string{"service.name": "shop", "deployment.environment.name": "production", "service.version": "2.14.1", "host.name": host} {
		if p.Resource[k] != want {
			t.Fatalf("the resource: %v", p.Resource)
		}
	}
	if p.Start.After(p.Time) || p.Start.Before(before.Add(-time.Second)) || time.Since(p.Time) > 5*time.Second {
		t.Fatalf("the period: %s to %s", p.Start, p.Time)
	}
}

func TestMetricsGoByThemselvesOnTheIntervalAndTheNextPeriodStartsOver(t *testing.T) {
	f := newFakeIngest(t)
	c := newClient()
	c.metrics.every = 60 * time.Millisecond
	c.Init(Options{Key: testKey, Host: f.URL, Metrics: "app", Batch: Batch{Interval: 100 * time.Millisecond}})
	t.Cleanup(func() { c.Close(time.Second) })
	c.Metric("queue", 3, nil)
	f.waitFor(t, "/v1/metrics", 1)
	c.Metric("orders", 2, nil, Counter)
	f.waitFor(t, "/v1/metrics", 2)
	points := f.points(t)
	if len(points) != 2 || points[0].Name != "queue" || points[0].Kind != "gauge" || points[0].Value != 3 || points[1].Name != "orders" || points[1].Value != 2 {
		t.Fatalf("the points: %+v", points)
	}
}

func TestTheUserAndTheFlagAreNotLabelsAndThePasswordDoesNotLeave(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{BeforeSend: func(kind string, data map[string]any) map[string]any {
		t.Errorf("a metric does not go through BeforeSend: %s %v", kind, data)
		return data
	}})
	c.WithUser(bg, "u_4932")
	c.Metric("logins", 1, Labels{"password": "must-not-leak", "customer": "529.982.247-25"})
	c.Flush(2 * time.Second)
	points := f.points(t)
	if len(points) != 1 || len(points[0].Labels) != 2 || points[0].Labels["password"] != Redacted || points[0].Labels["customer"] != Redacted {
		t.Fatalf("the labels: %+v", points)
	}
	if body := f.at("/v1/metrics")[0].Body; strings.Contains(body, "must-not-leak") || strings.Contains(body, "529.982") {
		t.Fatalf("this went out: %s", body)
	}
}

func TestWithFitaDownThePointWaitsInItsOwnQueueWithTheTimeOfThePeriod(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/metrics"] = http.StatusServiceUnavailable })
	c, _ := testClient(t, f, Options{Metrics: "app"})
	c.Metric("queue", 3, nil)
	closed := time.Now()
	if c.Flush(200 * time.Millisecond) {
		t.Fatal("the flush with Fita down returns false")
	}
	f.set(func(f *fakeIngest) { delete(f.status, "/v1/metrics") })
	time.Sleep(300 * time.Millisecond)
	if !c.Flush(3 * time.Second) {
		t.Fatal("did not send afterwards")
	}
	points := f.points(t)
	last := points[len(points)-1]
	if last.Value != 3 || last.Time.Sub(closed) > 100*time.Millisecond {
		t.Fatalf("the point keeps the time the period closed at: %+v (closed %s)", last, closed)
	}
}

type brokenStringer struct{}

func (brokenStringer) String() string { panic("it broke") }

type gatewayName string

func TestMetricNeverPanicsAndWarnsAboutWhatDidNotGo(t *testing.T) {
	(*Client)(nil).Metric("queue", 1, nil)
	newClient().Metric("queue", 1, nil) // off
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{})
	c.Metric("a", 1, Labels{"x": brokenStringer{}, "gateway": gatewayName("pix"), "wait": 2 * time.Second, "error": errors.New("x"), "p": &struct{}{}}, nil)
	c.Metric("b", math.NaN(), nil)
	c.Metric("b", math.Inf(1), nil)
	c.Metric("queue", 1, nil)
	c.Metric("queue", 2, nil, Counter)
	c.Metric("orders", -1, nil, Counter)
	c.Metric("huge", math.MaxFloat64, nil, Counter)
	c.Metric("huge", math.MaxFloat64, nil, Counter)
	c.Flush(2 * time.Second)
	for _, want := range []string{`"b" came without a number`, `"queue" is a gauge, and a call asked for a counter`, `"orders" (counter) does not take a negative value`} {
		if strings.Count(out.String(), want) != 1 {
			t.Fatalf("expected a warning %q: %s", want, out.String())
		}
	}
	points := f.points(t)
	if got := pointNames(points); strings.Join(got, ",") != "a,huge,queue" {
		t.Fatalf("the points: %v", got)
	}
	for _, p := range points {
		if p.Name == "a" && (p.Labels["gateway"] != "pix" || p.Labels["wait"] != "2s" || p.Labels["error"] != "" || p.Labels["p"] != "") {
			t.Fatalf("the labels: %v", p.Labels)
		}
	}
}

func TestTheLabelThatChangesEveryCallHasACapAndAWarning(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Metrics: "app"})
	for i := range 7000 {
		c.Metric("orders", 1, Labels{"order": i}, Counter)
	}
	c.Flush(2 * time.Second)
	points := f.points(t)
	if len(points) != 501 {
		t.Fatalf("500 series and the overflow one, got %d", len(points))
	}
	if n := len(f.at("/v1/metrics")); n != 1 {
		t.Fatalf("the two items of up to 500 points go in one request: %d", n)
	}
	sum := 0.0
	for _, p := range points {
		sum += p.Value
		if p.Labels["otel.metric.overflow"] == "true" && p.Value != 6500 {
			t.Fatalf("the overflow one: %+v", p)
		}
	}
	if sum != 7000 || strings.Count(out.String(), "went past the cap") != 1 {
		t.Fatalf("the sum %v, the warnings %s", sum, out.String())
	}
}

func TestTheKnownSeriesAreForgottenAfterADay(t *testing.T) {
	limits := defaultMetricLimits
	limits.series = 1
	a := newAggregator(makePolicy(RedactOptions{}), func(string, string) {}, limits)
	now := time.Now()
	a.now = func() time.Time { return now }
	a.knownSince = now
	labelOf := func(value string) string {
		a.record("p", 1, Labels{"u": value}, metricOptions{kind: kindCounter}, 1)
		return a.drain()[0].labels[0].value
	}
	if got := labelOf("1") + labelOf("2"); got != "1true" {
		t.Fatalf("within the day: %s", got)
	}
	now = now.Add(24 * time.Hour)
	labelOf("1") // this sending closes the day
	if got := labelOf("3"); got != "3" {
		t.Fatalf("the next day: %s", got)
	}
}

func TestConcurrentCallsAndSendsLoseNothing(t *testing.T) {
	a := newAggregator(makePolicy(RedactOptions{}), func(string, string) {}, defaultMetricLimits)
	stop, done := make(chan struct{}), make(chan float64)
	go func() {
		total := 0.0
		add := func() {
			for _, p := range a.drain() {
				if p.kind == kindHistogram {
					total += float64(p.count)
				} else {
					total += p.value
				}
			}
		}
		for {
			select {
			case <-stop:
				add()
				done <- total
				return
			default:
				add()
			}
		}
	}()
	var wg sync.WaitGroup
	for g := range 8 {
		wg.Go(func() {
			for i := range 2000 {
				a.record("orders", 1, Labels{"g": i % 7}, metricOptions{kind: kindCounter}, 1)
				a.record("time", float64(g), nil, metricOptions{kind: kindHistogram, unit: "s"}, 1)
				a.recordRequest("GET", "/orders/{id}", 200, 0.1)
			}
		})
	}
	wg.Wait()
	close(stop)
	if total := <-done; total != 8*2000*3 {
		t.Fatalf("lost a call: %v", total)
	}
}

// ----- what turns them on -----

func TestMetricsOffAppPublicKeyAndDevelopment(t *testing.T) {
	cases := []struct {
		name, env string
		o         Options
		want      string
	}{
		{"off sends nothing, not even the app's", "", Options{Metrics: "off"}, ""},
		{"app sends only the ones from Metric", "", Options{Metrics: "app"}, "queue"},
		{"the variable wins over the code", "app", Options{Metrics: "all"}, "queue"},
		{"the public key does not send metrics", "", Options{Key: "fita_br_pub_test1234567890"}, ""},
		{"in development, nothing goes out", "", Options{Env: "development"}, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if tc.env != "" {
				t.Setenv("FITA_METRICS", tc.env)
			}
			f := newFakeIngest(t)
			c, out := testClient(t, f, tc.o)
			c.Metric("queue", 1, nil)
			c.recordRequest("GET", "/x", 200, time.Millisecond)
			c.Close(2 * time.Second)
			if got := strings.Join(pointNames(f.points(t)), ","); got != tc.want {
				t.Fatalf("%q arrived, want %q", got, tc.want)
			}
			if tc.o.Env == "development" && !strings.Contains(out.String(), "metrics") {
				t.Fatalf("in development, stderr says how many would go out: %s", out.String())
			}
		})
	}
}

func TestAnUnknownModeWarnsAndKeepsTheDefault(t *testing.T) {
	f := newFakeIngest(t)
	t.Setenv("FITA_METRICS", "maybe")
	c, out := testClient(t, f, Options{})
	if !strings.Contains(out.String(), `"maybe"`) || !c.measuresRequests() {
		t.Fatalf("expected the warning and the default: %s", out.String())
	}
}

// ----- the process ones -----

func TestTheProcessMetricsGoOnceOnCloseWithTheOpenTelemetryNames(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	runtime.GC()
	runtime.GC()
	time.Sleep(20 * time.Millisecond)
	if !c.Close(2 * time.Second) {
		t.Fatal("close did not finish")
	}
	by := map[string]testingest.Point{}
	for _, p := range f.points(t) {
		if _, twice := by[p.Name]; twice || len(p.Labels) != 0 {
			t.Fatalf("each one goes once, without labels: %+v", p)
		}
		by[p.Name] = p
	}
	units := map[string]string{"go.memory.used": "By", "go.goroutine.count": "", "go.gc.duration": "s"}
	if _, ok := processCPU(); ok {
		units["process.cpu.utilization"] = "1"
	}
	if runtime.GOOS == "linux" {
		units["process.memory.usage"] = "By"
	}
	if len(by) != len(units) {
		t.Fatalf("got %v", by)
	}
	for name, unit := range units {
		p, ok := by[name]
		kind := "gauge"
		if name == "go.gc.duration" {
			kind = "histogram"
		}
		if !ok || p.Unit != unit || p.Kind != kind {
			t.Fatalf("%s: %+v", name, p)
		}
	}
	if cpu := by["process.cpu.utilization"].Value; cpu < 0 || cpu > 1 {
		t.Fatalf("the CPU goes from 0 to 1: %v", cpu)
	}
	if m := by["process.memory.usage"]; m.Name != "" && (m.Value < 1<<20 || m.Value > 1<<36) {
		t.Fatalf("the memory: %v", m.Value)
	}
	if gc := by["go.gc.duration"]; gc.Count < 2 || gc.Value <= 0 || gc.Value > 1 {
		t.Fatalf("the GC pauses: %+v", gc)
	}
	if by["go.memory.used"].Value < 1<<17 || by["go.goroutine.count"].Value < 2 {
		t.Fatalf("the runtime: %+v", by)
	}
}

func TestTheAppFlushDoesNotReadTheProcess(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Metric("queue", 1, nil)
	c.recordRequest("GET", "", 200, time.Millisecond)
	c.Flush(2 * time.Second)
	if got := strings.Join(pointNames(f.points(t)), ","); got != durationName+",queue" {
		t.Fatalf("the flush sends the app's and the requests': %s", got)
	}
}

func TestTheProcessMetricsAlsoGoOnTheInterval(t *testing.T) {
	f := newFakeIngest(t)
	c := newClient()
	c.metrics.every = 50 * time.Millisecond
	c.Init(Options{Key: testKey, Host: f.URL, Batch: Batch{Interval: 100 * time.Millisecond}})
	t.Cleanup(func() { c.Close(time.Second) })
	f.waitFor(t, "/v1/metrics", 1)
	if got := pointNames(f.points(t)); !slices.Contains(got, "go.goroutine.count") {
		t.Fatalf("got %v", got)
	}
}

func TestInAFunctionNeitherTheProcessNorTheHostName(t *testing.T) {
	t.Setenv("AWS_LAMBDA_FUNCTION_NAME", "charge")
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Metric("queue", 1, nil)
	c.Close(2 * time.Second)
	points := f.points(t)
	if len(points) != 1 || points[0].Name != "queue" {
		t.Fatalf("the points: %+v", points)
	}
	if _, ok := points[0].Resource["host.name"]; ok {
		t.Fatalf("the resource: %v", points[0].Resource)
	}
}

func TestThePanicThatKillsTheAppSendsTheMetricsToo(t *testing.T) {
	f := newFakeIngest(t)
	if code := exitCode(fixture(t, "metric-panic", f).Run()); code != 2 {
		t.Fatalf("exited with %d", code)
	}
	got := pointNames(f.points(t))
	if !slices.Contains(got, "orders") || !slices.Contains(got, "go.goroutine.count") {
		t.Fatalf("got %v", got)
	}
}

func TestTheRequestHookIsThePackageClient(t *testing.T) {
	if hook.MeasuresRequests() {
		t.Fatal("without Init, nobody measures")
	}
	hook.RequestDuration("GET", "/x", 200, time.Second) // does nothing
}

// ----- how much it costs -----

func quietAggregator() *aggregator {
	return newAggregator(makePolicy(RedactOptions{}), func(string, string) {}, defaultMetricLimits)
}

// The cost in allocations is not a matter of benchmark opinion: a repeated call does not allocate.
func TestARepeatedCallDoesNotAllocate(t *testing.T) {
	c := newClient()
	c.metrics.aggregator.Store(quietAggregator())
	c.metrics.aggregator.Load().requests = true
	calls := map[string]func(){
		"gauge without labels": func() { c.Metric("queue", 7, nil) },
		"counter with two labels": func() {
			c.Metric("orders", 1, Labels{"gateway": "pix", "paid": true}, Counter)
		},
		"histogram with a unit": func() { c.Metric("billing", 0.2, nil, Histogram, Unit("s")) },
		"request":               func() { c.recordRequest("GET", "/orders/{id}", 200, 30*time.Millisecond) },
	}
	for name, call := range calls {
		call() // the first one creates the series
		if n := testing.AllocsPerRun(1000, call); n != 0 {
			t.Errorf("%s: %v allocations per call", name, n)
		}
	}
}

func BenchmarkMetric(b *testing.B) {
	c := newClient()
	c.metrics.aggregator.Store(quietAggregator())
	b.Run("no labels", func(b *testing.B) {
		b.ReportAllocs()
		for b.Loop() {
			c.Metric("queue", 7, nil)
		}
	})
	b.Run("two labels", func(b *testing.B) {
		b.ReportAllocs()
		for b.Loop() {
			c.Metric("orders", 1, Labels{"gateway": "pix", "shop": "a"}, Counter)
		}
	})
	b.Run("two labels in parallel", func(b *testing.B) {
		b.ReportAllocs()
		b.RunParallel(func(pb *testing.PB) {
			for pb.Next() {
				c.Metric("orders", 1, Labels{"gateway": "pix", "shop": "a"}, Counter)
			}
		})
	})
	b.Run("request", func(b *testing.B) {
		c.metrics.aggregator.Load().requests = true
		b.ReportAllocs()
		for b.Loop() {
			c.recordRequest("GET", "/orders/{id}", 200, 30*time.Millisecond)
		}
	})
	b.Run("new label on every call", func(b *testing.B) {
		b.ReportAllocs()
		i := 0
		for b.Loop() {
			i++
			c.Metric("bad", 1, Labels{"order": i}, Counter)
		}
	})
	b.Run("close 2000 series", func(b *testing.B) {
		for b.Loop() {
			b.StopTimer()
			a := quietAggregator()
			for i := range 2000 {
				a.record(fmt.Sprint("m", i%5), 1, Labels{"i": i}, metricOptions{kind: kindCounter}, 1)
			}
			b.StartTimer()
			a.drain()
		}
	})
}

// ----- the labels -----

// The shortcut's key comes from the value as the app gave it: two different values can never add up in the same series.
func TestEachLabelValueIsItsOwnSeriesWhateverItsType(t *testing.T) {
	a := quietAggregator()
	many := Labels{}
	for i := range shortcutLabels + 1 {
		many[fmt.Sprintf("l%02d", i)] = i
	}
	calls := []Labels{
		nil, {"v": 1}, {"v": int64(2)}, {"v": int32(3)}, {"v": 1.5}, {"v": true}, {"v": false}, {"v": uint8(9)}, {"w": 1},
		{"v": strings.Repeat("a", shortcutBytes+1)}, {"v": strings.Repeat("b", shortcutBytes-5), "w": "x"}, many,
	}
	for range 3 {
		for _, labels := range calls {
			a.record("m", 1, labels, metricOptions{kind: kindCounter}, 1)
		}
	}
	seen := map[string]bool{}
	for _, p := range a.drain() {
		if p.value != 3 {
			t.Errorf("the series %v added up to %v", p.labels, p.value)
		}
		seen[fmt.Sprint(p.labels)] = true
	}
	if len(seen) != len(calls) || !seen["[{v 1.5}]"] || !seen["[{v true}]"] || !seen["[{v 9}]"] {
		t.Fatalf("expected %d series, got %d: %v", len(calls), len(seen), seen)
	}
}

func TestAMetricOrALabelWithoutANameDoesNotGo(t *testing.T) {
	a := quietAggregator()
	a.record("  ", 1, nil, metricOptions{}, 1)
	a.record("queue", 1, Labels{"": "x"}, metricOptions{}, 1)
	if points := a.drain(); len(points) != 1 || len(points[0].labels) != 0 {
		t.Fatalf("the points: %+v", points)
	}
}

// ----- Go's runtime -----

func TestTheMiddleOfARangeWithoutOneOfTheSides(t *testing.T) {
	for _, tc := range []struct{ low, high, want float64 }{
		{1, 3, 2}, {math.Inf(-1), 0.5, 0.5}, {math.Inf(-1), -1, 0}, {2, math.Inf(1), 2},
	} {
		if got := middle(tc.low, tc.high); got != tc.want {
			t.Errorf("from %v to %v: %v, want %v", tc.low, tc.high, got, tc.want)
		}
	}
}
