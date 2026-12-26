// The end-to-end test scenario (e2e/README.md), with the SDK, the traces, fitahttp and slog, set up as the
// documentation tells a customer's app to. Everything comes from the environment: FITA_KEY, FITA_HOST, FITA_SERVICE
// and FITA_RELEASE (the code of the run).
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"log/slog"
	"net"
	"net/http"
	"os"
	"regexp"
	"time"

	"go.opentelemetry.io/otel"

	fita "fita.sh/go"
	"fita.sh/go/fitahttp"
	"fita.sh/go/tracing"
)

var (
	run      = os.Getenv("FITA_RELEASE")
	problems []string
)

func expect(what string, got, want any) {
	if got != want {
		problems = append(problems, fmt.Sprintf("%s: got %v, want %v", what, got, want))
	}
}

// GatewayError is the app's error, caused by another one.
type GatewayError struct{ cause error }

func (e *GatewayError) Error() string { return "gateway down " + run }
func (e *GatewayError) Unwrap() error { return e.cause }

func charge() error {
	return &GatewayError{cause: errors.New("database timeout")}
}

// checkout is the user's work, inside a request that the app itself receives.
func checkout(w http.ResponseWriter, r *http.Request) {
	ctx := fita.WithUser(r.Context(), "u_4932")
	expect("new-checkout", fita.Flag(ctx, "new-checkout", false), true)
	expect("internal-limit", fita.Flag(ctx, "internal-limit", false), true)
	fita.Identify(ctx, "u_4932", fita.Traits{Email: "ana@example.com", Company: "Shop X"})
	fita.Track(ctx, "purchased", fita.Fields{"revenue": 129.9, "order": 88231})
	fita.Info(ctx, "charging order", fita.Fields{"order": 88231, "password": "must-not-leak", "cpf": "529.982.247-25",
		"prompt_tokens": 812, "hasPassword": true, "token_count": 3, "reset_token": 482913})
	slog.InfoContext(ctx, "order 88231 confirmed")
	// a structured logger's line: its own message, level and fields (contract/log-lines.json)
	log.Print(`{"message":"payment queued","severity":"warning","gateway":"pix"}`)
	// a span without an error inside the request with an error, through the app's OpenTelemetry: it has to arrive
	// along with it, with fraction 0
	_, span := otel.Tracer("scenario").Start(ctx, "check stock")
	span.End()
	if err := charge(); err != nil {
		id := fita.CaptureError(ctx, err, fita.Fields{"order": 88231})
		expect("error id", regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(id), true)
	}
	// two calls become a single point, with the sum
	for range 2 {
		fita.Metric("orders.paid", 1, fita.Labels{"gateway": "pix", "password": "must-not-leak"}, fita.Counter)
	}
	fita.Metric("queue.emails", 7, nil)
	fita.Metric("charge.duration", 0.2, nil, fita.Histogram, fita.Unit("s"))
	w.WriteHeader(http.StatusBadGateway)
}

// stock is the request without an error: with fraction 0, it does not become a trace.
func stock(w http.ResponseWriter, r *http.Request) {
	fita.Info(r.Context(), "stock checked", nil)
	w.WriteHeader(http.StatusOK)
}

// health is the probe, failing: even with an error, the routine does not become a trace (contract/routine.json).
func health(w http.ResponseWriter, r *http.Request) {
	fita.Info(r.Context(), "health probed", nil)
	w.WriteHeader(http.StatusServiceUnavailable)
}

// get calls the app's own server and returns the status (0 if the call failed).
func get(caller *http.Client, url string) int {
	resp, err := caller.Get(url)
	if err != nil {
		return 0
	}
	resp.Body.Close()
	return resp.StatusCode
}

func main() {
	// the traces start before the SDK: whatever is born before Init waits for it
	traces := tracing.Start(tracing.Options{})
	// a name that looks like a credential's and is not one: the app lets it through (contract/redact.json, version 2)
	fita.Init(fita.Options{Redact: fita.RedactOptions{Allow: []string{"token_count"}}})
	// the app's log: slog keeps writing to stderr, and Fita gets it too
	slog.SetDefault(fita.Logger())

	ctx := context.Background()
	expect("flag before the rules", fita.Flag(ctx, "new-checkout", false), false)
	expect("ready", fita.Ready(5*time.Second), true)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	mux := http.NewServeMux()
	// the route has a parameter, so that the check of the metrics sees the template (/v1/{step}) go out, and not the
	// address (/v1/checkout)
	mux.HandleFunc("GET /v1/{step}", func(w http.ResponseWriter, r *http.Request) {
		switch r.PathValue("step") {
		case "checkout":
			checkout(w, r)
		case "stock":
			stock(w, r)
		default:
			http.NotFound(w, r)
		}
	})
	mux.HandleFunc("GET /healthz", health)
	server := &http.Server{Handler: fitahttp.Handler(mux)}
	go func() { _ = server.Serve(ln) }()
	// no proxy: the call goes to the machine itself
	caller := &http.Client{Transport: &http.Transport{Proxy: nil}, Timeout: 10 * time.Second}
	base := "http://" + ln.Addr().String()
	expect("the request responded", get(caller, base+"/v1/checkout?token=must-not-leak"), http.StatusBadGateway)
	expect("the health probe responded", get(caller, base+"/healthz"), http.StatusServiceUnavailable)
	expect("the request without an error responded", get(caller, base+"/v1/stock"), http.StatusOK)
	shutdown, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	_ = server.Shutdown(shutdown)

	expect("close", fita.Close(10*time.Second), true)
	_ = traces.Shutdown(ctx)

	if len(problems) > 0 {
		fmt.Fprintln(os.Stderr, "the scenario failed:")
		for _, p := range problems {
			fmt.Fprintln(os.Stderr, "  "+p)
		}
		os.Exit(2)
	}
}
