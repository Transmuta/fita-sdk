package fita

// Sending over the network: the standard library's net/http, with a Transport of the SDK's own (an app that
// instruments http.DefaultTransport does not see Fita's requests become spans), the standard TLS verification, a
// timeout and no following of redirects.

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/tls"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strconv"
	"time"
)

const (
	gzipFrom = 1024
	sendWait = 10 * time.Second
)

// sendResult is what to do with a request: it worked, try again (network, 408, 429, 5xx, with Retry-After when it
// comes) or give up (the rest of the 4xx: rejected key, plan without the product, invalid body). Giving up means
// warning once and dropping it: repeating a 401 does not fix it and would waste the app's network.
type sendResult struct {
	ok         bool
	retry      bool
	retryAfter time.Duration // 0: no Retry-After
	status     int
	code       string
}

var (
	sent      = sendResult{ok: true}
	tryAgain  = sendResult{retry: true}
	sdkClient = &http.Client{
		Transport: &http.Transport{
			Proxy:                 http.ProxyFromEnvironment,
			DialContext:           (&net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			TLSClientConfig:       &tls.Config{MinVersion: tls.VersionTLS12},
			TLSHandshakeTimeout:   5 * time.Second,
			ResponseHeaderTimeout: sendWait,
			IdleConnTimeout:       60 * time.Second,
			MaxIdleConnsPerHost:   errorsAtOnce + 4, // one per error in flight, and one for each other queue
			ForceAttemptHTTP2:     true,
		},
		// redirects are not followed: the key does not go to another address, nor again later
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Timeout:       sendWait,
	}
)

// parseRetryAfter reads the header, in seconds or as a date, capped at the longest backoff. Zero: it did not
// come, or is no good.
func parseRetryAfter(header string) time.Duration {
	if header == "" {
		return 0
	}
	var d time.Duration
	if secs, err := strconv.ParseFloat(header, 64); err == nil {
		if secs != secs || secs <= 0 {
			return 0
		}
		d = time.Duration(secs * float64(time.Second))
	} else if when, err := http.ParseTime(header); err == nil {
		d = time.Until(when)
	} else {
		return 0
	}
	if d <= 0 {
		return 0
	}
	return min(d, maxBackoff)
}

// refusalCode is the code of the error Fita wrote in the response, for the warning.
func refusalCode(status int, body []byte) string {
	var parsed struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if json.Unmarshal(body, &parsed) == nil && parsed.Error.Code != "" {
		if len(parsed.Error.Code) > 64 {
			return parsed.Error.Code[:64]
		}
		return parsed.Error.Code
	}
	return "http_" + strconv.Itoa(status)
}

// newRequest builds a request with the headers. The ctx is the SDK's, and never the app's: the sending does not die
// with the request that caused it, nor does it become one of its spans.
func newRequest(ctx context.Context, method, url string, headers map[string]string, body []byte) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	return req, nil
}

// httpSend makes a POST with a timeout, and gzip from 1 KB up, in a context of the SDK's own. It never
// panics.
func httpSend(url string, headers map[string]string, body []byte) (result sendResult) {
	defer func() {
		if recover() != nil {
			result = tryAgain
		}
	}()
	payload, gzipped := compress(body)
	ctx, cancel := context.WithTimeout(context.Background(), sendWait)
	defer cancel()
	req, err := newRequest(ctx, http.MethodPost, url, headers, payload)
	if err != nil {
		return sendResult{code: "request"}
	}
	if gzipped {
		req.Header.Set("content-encoding", "gzip")
	}
	resp, err := sdkClient.Do(req)
	if err != nil {
		return tryAgain
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	// reading the body to the end lets the connection be reused
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64*1024))
	return resultOf(resp.StatusCode, resp.Header.Get("retry-after"), raw)
}

// compress compresses the body from 1 KB up: below that, gzip is not worth it.
func compress(body []byte) ([]byte, bool) {
	if len(body) < gzipFrom {
		return body, false
	}
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if _, err := zw.Write(body); err != nil || zw.Close() != nil {
		return body, false
	}
	return buf.Bytes(), true
}

// resultOf says what to do with Fita's response.
func resultOf(status int, retryAfter string, body []byte) sendResult {
	switch {
	case status >= 200 && status < 300:
		return sent
	case status >= 300 && status < 400:
		// repeating does not change the destination: warn and drop it, like a 4xx
		return sendResult{status: status, code: "redirect"}
	case status == http.StatusRequestTimeout || status == http.StatusTooManyRequests ||
		(status >= 500 && status != http.StatusNotImplemented):
		return sendResult{retry: true, retryAfter: parseRetryAfter(retryAfter)}
	}
	return sendResult{status: status, code: refusalCode(status, body)}
}

// httpGet makes a GET: (status, etag, body). A network error is returned, for the caller to decide the backoff.
func httpGet(url string, headers map[string]string) (int, string, []byte, error) {
	return exchange(http.MethodGet, url, headers, nil, 16*1024*1024)
}

// httpPostJSON is a POST with a response, for the cohort question: (status, body).
func httpPostJSON(url string, headers map[string]string, body []byte) (int, []byte, error) {
	status, _, raw, err := exchange(http.MethodPost, url, headers, body, 1024*1024)
	return status, raw, err
}

// exchange makes a request and reads the response, up to limit bytes: (status, etag, body).
func exchange(method, url string, headers map[string]string, body []byte, limit int64) (int, string, []byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), sendWait)
	defer cancel()
	req, err := newRequest(ctx, method, url, headers, body)
	if err != nil {
		return 0, "", nil, err
	}
	resp, err := sdkClient.Do(req)
	if err != nil {
		return 0, "", nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	if err != nil {
		return 0, "", nil, err
	}
	return resp.StatusCode, resp.Header.Get("etag"), raw, nil
}
