package fitahttp_test

// What goes along with the error of a request: its route, its steps and its device. And what is not a request.

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	fita "fita.sh/go"
	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/testingest"
)

func steps(ev map[string]any) string {
	crumbs, _ := ev["breadcrumbs"].(map[string]any)
	values, _ := crumbs["values"].([]any)
	var out []string
	for _, v := range values {
		s := v.(map[string]any)
		if data, ok := s["data"].(map[string]any); ok {
			out = append(out, fmt.Sprint(data["method"], " ", data["url"], " ", data["status_code"]))
			continue
		}
		out = append(out, fmt.Sprint(s["message"]))
	}
	return strings.Join(out, ", ")
}

func TestTheErrorHasTheRouteTheLogsAndTheCallsOfItsRequest(t *testing.T) {
	stock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusTeapot) }))
	defer stock.Close()
	down := httptest.NewServer(nil)
	down.Close()
	client := fitahttp.Client()
	call := func(ctx context.Context, url string) {
		req, _ := http.NewRequestWithContext(ctx, "", url, nil)
		if resp, err := client.Do(req); err == nil {
			resp.Body.Close()
		}
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /orders/{id}", func(_ http.ResponseWriter, r *http.Request) {
		ctx := fita.WithUser(r.Context(), "u_4932")
		fita.Info(ctx, "charging", nil)
		call(ctx, stock.URL+"/items/a8F3kz9QpL2mX7vB4nR1?token=abc")
		call(ctx, down.URL+"/")
		if r.PathValue("id") == "captured" {
			fita.CaptureError(ctx, errors.New("captured"), nil)
			return
		}
		panic("the handler broke")
	})
	srv, _ := serve(t, fitahttp.Handler(mux))
	for _, id := range []string{"captured", "88231"} {
		if resp, err := http.Post(srv.URL+"/orders/"+id+"?email=ana@example.com", "", nil); err == nil {
			resp.Body.Close()
		}
	}
	events := errorsSent(t)
	if len(events) != 2 {
		t.Fatalf("%d errors", len(events))
	}
	want := "charging, GET " + stock.URL + "/items/[redacted] 418, GET " + down.URL + "/ <nil>"
	for _, ev := range events {
		if r, _ := ev["request"].(map[string]any); r["method"] != "POST" || r["url"] != "/orders/{id}" {
			t.Errorf("the request: %v", ev["request"])
		}
		if got := steps(ev); got != want {
			t.Errorf("the steps: %s", got)
		}
	}
	if body := strings.Join(ingest.Bodies("/api/1/envelope/"), ""); strings.Contains(body, "88231") || strings.Contains(body, "ana@example.com") {
		t.Fatalf("the address went out: %s", body)
	}
}

func TestTheProbeAndTheStaticFileAreNotMeasuredAndTheirErrorsStillGo(t *testing.T) {
	fresh(t)
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	srv, _ := serve(t, fitahttp.Handler(fitahttp.Handler(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/healthz" {
			panic("the probe broke")
		}
	}))))
	for _, path := range []string{"/healthz", "/app.js", "/x"} {
		_, _ = get(t, srv.URL+path)
	}
	expectDurations(t, "GET - 200 x1")
	if got := errorsSent(t); len(got) != 1 || testingest.ErrorValue(got[0]) != "the probe broke" {
		t.Fatalf("the errors: %v", got)
	}
}

func TestTheStepsOfFiftyRequestsDoNotMix(t *testing.T) {
	client := fitahttp.Client()
	other := httptest.NewServer(http.NotFoundHandler())
	defer other.Close()
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		id := r.URL.Query().Get("id")
		ctx := fita.WithUser(r.Context(), id)
		fita.Info(ctx, id, nil)
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, other.URL+"/"+id, nil)
		if resp, err := client.Do(req); err == nil {
			resp.Body.Close()
		}
		panic(id)
	})))
	var wg sync.WaitGroup
	for i := range 50 {
		wg.Go(func() { _, _ = get(t, fmt.Sprintf("%s/?id=u%d", srv.URL, i)) })
	}
	wg.Wait()
	events := errorsSent(t)
	if len(events) != 50 {
		t.Fatalf("%d errors", len(events))
	}
	for _, ev := range events {
		id := testingest.ErrorValue(ev)
		if got := steps(ev); got != id+", GET "+other.URL+"/"+id+" 404" || ev["user"].(map[string]any)["id"] != id {
			t.Fatalf("of %s: %s", id, got)
		}
	}
}
