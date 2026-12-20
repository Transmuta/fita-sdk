package fita

// Sending to a fake ingest: what Fita's response does to the batch.

import (
	"bytes"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestAccepted202IsSuccessAndTheBigBodyGoesInGzip(t *testing.T) {
	f := newFakeIngest(t)
	small := httpSend(f.URL+"/v1/logs", map[string]string{"content-type": "application/json"}, []byte(`[1]`))
	big := httpSend(f.URL+"/v1/logs", nil, []byte("["+strings.Repeat(`"x",`, 400)+`"x"]`))
	if !small.ok || !big.ok {
		t.Fatalf("results: %+v %+v", small, big)
	}
	reqs := f.at("/v1/logs")
	if reqs[0].Headers.Get("content-encoding") != "" || reqs[1].Headers.Get("content-encoding") != "gzip" {
		t.Fatalf("gzip: %v / %v", reqs[0].Headers, reqs[1].Headers)
	}
	if !strings.HasPrefix(reqs[1].Body, `["x",`) {
		t.Fatalf("the body: %q", reqs[1].Body[:10])
	}
}

func TestARedirectIsRefusedAndNotFollowed(t *testing.T) {
	f := newFakeIngest(t)
	var followed bool
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { followed = true }))
	defer other.Close()
	f.set(func(f *fakeIngest) {
		f.status["/v1/logs"] = 307
		f.headers["/v1/logs"] = map[string]string{"location": other.URL + "/steal"}
	})
	r := httpSend(f.URL+"/v1/logs", map[string]string{"authorization": "Bearer x"}, []byte("[]"))
	if r.ok || r.retry || r.code != "redirect" || followed {
		t.Fatalf("result %+v, followed %v", r, followed)
	}
}

func TestStatus429And503RetryWithRetryAfter(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) {
		f.status["/a"] = 429
		f.headers["/a"] = map[string]string{"retry-after": "7"}
		f.status["/b"] = 503
	})
	a := httpSend(f.URL+"/a", nil, []byte("[]"))
	b := httpSend(f.URL+"/b", nil, []byte("[]"))
	if !a.retry || a.retryAfter != 7*time.Second || !b.retry || b.retryAfter != 0 {
		t.Fatalf("%+v %+v", a, b)
	}
	if got := parseRetryAfter(time.Now().Add(time.Hour).UTC().Format(http.TimeFormat)); got != maxBackoff {
		t.Fatalf("a Retry-After as a date is capped at 5 min: %v", got)
	}
}

func TestThe4xxBringsTheRefusalCode(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/logs"] = 403 })
	r := httpSend(f.URL+"/v1/logs", nil, []byte("[]"))
	if r.ok || r.retry || r.status != 403 || r.code != "forced" {
		t.Fatalf("%+v", r)
	}
}

func TestNetworkDownRetries(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()
	if r := httpSend("http://"+addr+"/v1/logs", nil, bytes.Repeat([]byte("x"), 10)); !r.retry {
		t.Fatalf("%+v", r)
	}
}

func TestRetryAfterThatMakesNoSenseIsIgnored(t *testing.T) {
	for header, want := range map[string]time.Duration{
		"": 0, "x": 0, "-5": 0, "0": 0, "NaN": 0, "1.5": 1500 * time.Millisecond, "9999": maxBackoff,
		time.Now().Add(-time.Hour).UTC().Format(http.TimeFormat): 0,
	} {
		if got := parseRetryAfter(header); got != want {
			t.Errorf("%q: %s, want %s", header, got, want)
		}
	}
}

func TestTheRefusalCodeIsShortAndNeverEmpty(t *testing.T) {
	for body, want := range map[string]string{
		"<html>":       "http_400",
		`{"error":{}}`: "http_400",
		`{"error":{"code":"` + strings.Repeat("a", 100) + `"}}`: strings.Repeat("a", 64),
	} {
		if got := resultOf(400, "", []byte(body)); got.code != want || got.retry || got.ok {
			t.Errorf("%s: %+v", body, got)
		}
	}
	// repeating does not fix a 501, and it does fix the other 5xx
	if resultOf(501, "", nil).retry || !resultOf(500, "", nil).retry || !resultOf(408, "", nil).retry {
		t.Error("what is repeated")
	}
}

func TestAnAnswerCutInTheMiddleIsANetworkError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("content-length", "100")
		_, _ = w.Write([]byte(`{"flags":`))
	}))
	defer srv.Close()
	if _, _, body, err := httpGet(srv.URL, nil); err == nil || body != nil {
		t.Fatalf("the half answer went through: %q", body)
	}
}

func TestABadAddressIsNotRetried(t *testing.T) {
	if r := httpSend("http://\x7f", nil, nil); r.ok || r.retry || r.code != "request" {
		t.Fatalf("%+v", r)
	}
}
