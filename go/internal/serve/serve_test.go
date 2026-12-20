package serve

// What the middlewares (fitahttp, fitagin, fitaecho) have in common: the status the caller received and the request
// measured only once.

import (
	"context"
	"net/http"
	"testing"
	"time"

	"fita.sh/go/internal/hook"
)

func TestReceivedIsZeroWhenNobodyGotTheAnswer(t *testing.T) {
	gone, cancel := context.WithCancel(context.Background())
	cancel()
	late, stop := context.WithTimeout(context.Background(), 0)
	defer stop()
	for _, tc := range []struct {
		name    string
		ctx     context.Context
		status  int
		written bool
		want    int
	}{
		{"with the connection up", context.Background(), 500, false, 500},
		{"gave up before", gone, 200, false, 0},
		{"gave up halfway", gone, 200, true, 200},
		{"the error of the canceled ctx itself", gone, 500, true, 0},
		{"the app's timeout is not giving up", late, 504, false, 504},
	} {
		if got := Received(tc.ctx, tc.status, tc.written); got != tc.want {
			t.Errorf("%s: %d, want %d", tc.name, got, tc.want)
		}
	}
}

// measuring turns on the measurement of the requests, keeping what arrives.
func measuring(t *testing.T, on bool) *[]string {
	t.Helper()
	measures, duration := hook.MeasuresRequests, hook.RequestDuration
	t.Cleanup(func() { hook.MeasuresRequests, hook.RequestDuration = measures, duration })
	got := &[]string{}
	hook.MeasuresRequests = func() bool { return on }
	hook.RequestDuration = func(method, route string, status int, _ time.Duration) {
		*got = append(*got, method+" "+route+" "+http.StatusText(status))
	}
	return got
}

func TestTheOuterMeasureCountsAndTheInnerOneOnlySaysTheRoute(t *testing.T) {
	got := measuring(t, true)
	type appKey struct{}
	ctx, outer := Time(context.WithValue(context.Background(), appKey{}, "from the app"))
	if ctx.Value(appKey{}) != "from the app" {
		t.Fatal("the measurement's ctx lost what the app put there")
	}
	_, inner := Time(ctx)
	inner.End("GET", "/orders/{id}", 200)
	if len(*got) != 0 {
		t.Fatalf("the inner one counted: %v", *got)
	}
	outer.End("GET", "", 200)
	if len(*got) != 1 || (*got)[0] != "GET /orders/{id} OK" {
		t.Fatalf("the measurement: %v", *got)
	}
}

func TestWithTheMetricsOffTheContextComesBackTheSame(t *testing.T) {
	got := measuring(t, false)
	ctx, m := Time(context.Background())
	m.End("GET", "/", 200)
	if ctx != context.Background() || len(*got) != 0 {
		t.Fatalf("measured without anyone asking: %v", *got)
	}
}

func TestHostOnly(t *testing.T) {
	for in, want := range map[string]string{"shop.com:8080": "shop.com", "shop.com": "shop.com", "[::1]:80": "::1"} {
		if got := hostOnly(in); got != want {
			t.Errorf("%q became %q", in, got)
		}
	}
}
