// Package fita is the Fita SDK for Go (https://fita.sh/docs/sdk): logs, errors, metrics, Analytics and
// Flags, with only the standard library.
//
//	func main() {
//		fita.Init(fita.Options{Service: "checkout"}) // the secret key comes from FITA_KEY
//		defer fita.Close(2 * time.Second)
//		defer fita.Recover()
//		slog.SetDefault(fita.Logger())
//
//		http.ListenAndServe(":8080", fitahttp.Handler(routes()))
//	}
//
//	func charge(w http.ResponseWriter, r *http.Request) {
//		ctx := fita.WithUser(r.Context(), user.ID)
//		if fita.Flag(ctx, "free-shipping", false) {
//			...
//		}
//		fita.Info(ctx, "charged", fita.Fields{"order": order.ID})
//	}
//
// The rules that hold for everything here:
//
//   - it never takes the app down. No public call returns an error or panics: an internal error becomes
//     a warning on stderr, at most once per minute for each topic. With Fita down, the app goes on the
//     same, and the flags answer the fallback or the last rule they have;
//   - nothing goes out without passing through the redaction, which runs after BeforeSend: not even the
//     app's code can send a password by accident;
//   - the key only goes over HTTPS and in the header, never in the address.
//
// The user (WithUser) and the variant of each flag that was read travel in the context.Context: the logs,
// errors and events made with the same ctx carry both. The traces live in the fita.sh/go/tracing module,
// through the app's OpenTelemetry.
//
// The integrations with the standard library live here, in separate packages: fita.sh/go/fitahttp (the
// HTTP server and client) and fita.sh/go/fitasql (database/sql). Those for third-party libraries are
// separate modules, each depending only on its own library: fita.sh/go/fitazap, fita.sh/go/fitazerolog,
// fita.sh/go/fitagin and fita.sh/go/fitaecho.
package fita

import (
	"context"
	"log/slog"
	"time"
)

var std = newClient()

// Default is the client behind the package functions.
func Default() *Client { return std }

// Init starts the SDK. The environment variables win over Options. Calling it again changes nothing.
func Init(o Options) { std.Init(o) }

// Debug sends a log at the debug level, with the user, the variant and the trace of ctx.
func Debug(ctx context.Context, message string, fields Fields) {
	std.logPublic(ctx, "debug", message, fields)
}

// Info sends a log at the info level, with the user, the variant and the trace of ctx.
func Info(ctx context.Context, message string, fields Fields) {
	std.logPublic(ctx, "info", message, fields)
}

// Warn sends a log at the warn level, with the user, the variant and the trace of ctx.
func Warn(ctx context.Context, message string, fields Fields) {
	std.logPublic(ctx, "warn", message, fields)
}

// Error sends a log at the error level. To send an error to Errors, use CaptureError.
func Error(ctx context.Context, message string, fields Fields) {
	std.logPublic(ctx, "error", message, fields)
}

// CaptureError sends an error to Errors, with the errors.Unwrap chain (and the errors.Join one) and the
// caller's stack. It returns the event id, or "".
func CaptureError(ctx context.Context, err error, fields Fields) string {
	return std.CaptureError(ctx, err, fields)
}

// Heartbeat says that the job of the heartbeat with this slug (in Monitors) ran, or failed with fita.Failed. The
// heartbeat must accept the Sentry check-in, an option in it.
//
//	fita.Heartbeat("backup-nightly", fita.Took(time.Since(started)))
func Heartbeat(slug string, options ...HeartbeatOption) { std.Heartbeat(slug, options...) }

// WithHeartbeat runs the job, says how it went and returns its error.
func WithHeartbeat(slug string, job func() error) error { return std.WithHeartbeat(slug, job) }

// Identify says who the user is, for Analytics: the email, the company and the properties in KeepProperties.
func Identify(ctx context.Context, id string, traits Traits) { std.Identify(ctx, id, traits) }

// Track sends an event of your own. The revenue property, in BRL, becomes revenue.
func Track(ctx context.Context, event string, properties Fields) {
	std.Track(ctx, event, properties)
}

// Metric adds up one of the app's numbers: the size of a queue (the default, Gauge), the orders placed (Counter)
// or how long the charge took (Histogram, with the Unit). It adds up in the process and goes out every minute, one
// point per combination of labels: what changes on every call (the order id) cannot be a label.
//
//	fita.Metric("orders", 1, fita.Labels{"gateway": "pix"}, fita.Counter)
func Metric(name string, value float64, labels Labels, options ...MetricOption) {
	std.Metric(name, value, labels, options...)
}

// Flag answers whether the flag is on for the user of ctx, right away; without the rules, the fallback.
func Flag(ctx context.Context, name string, fallback bool) bool {
	return std.Flag(ctx, name, fallback)
}

// Variant answers the variant (or the value, in a configuration flag) for the user of ctx.
func Variant(ctx context.Context, name string, fallback string) string {
	return std.Variant(ctx, name, fallback)
}

// AllFlags is every flag decided for the user of ctx, without counting that they saw it.
func AllFlags(ctx context.Context) map[string]FlagDecision { return std.AllFlags(ctx) }

// BrowserFlags is AllFlags with only the flags that Fita marks for the browser, for the page to start with them
// (bootstrap, in the browser SDK).
func BrowserFlags(ctx context.Context) map[string]FlagDecision { return std.BrowserFlags(ctx) }

// WithUser returns a ctx that belongs to the user id. traits says what the flag rules compare.
//
//	ctx = fita.WithUser(ctx, user.ID, fita.Traits{Email: user.Email, Properties: fita.Fields{"plan": user.Plan}})
func WithUser(ctx context.Context, id string, traits ...Traits) context.Context {
	return std.WithUser(ctx, id, traits...)
}

// WithFields returns a ctx whose logs and errors carry these fields.
func WithFields(ctx context.Context, fields Fields) context.Context {
	return std.WithFields(ctx, fields)
}

// Ready waits for the flag rules for up to timeout: true if they arrived.
func Ready(timeout time.Duration) bool { return std.Ready(timeout) }

// Flush sends what is in the queue and waits for up to timeout: true if everything was sent. Use it at the end of
// a serverless function.
func Flush(timeout time.Duration) bool { return std.Flush(timeout) }

// Close runs Flush and stops the SDK: after it nothing else goes out, and the flags keep the last rules.
// Use it in a defer in main: Go tells nobody when main ends.
func Close(timeout time.Duration) bool { return std.Close(timeout) }

// SlogHandler returns a slog.Handler that sends each record to Fita and passes it on to next (the app's
// handler, which keeps writing as before). The level that counts is next's; with a nil next, the SDK's
// LogLevel. Use the ctx (slog.InfoContext) for the log to carry the user, the variant and the trace:
//
//	slog.SetDefault(slog.New(fita.SlogHandler(slog.NewTextHandler(os.Stderr, nil))))
func SlogHandler(next slog.Handler) slog.Handler { return std.SlogHandler(next) }

// Logger returns a *slog.Logger that sends each record to Fita and keeps writing where slog.Default
// wrote (stderr, if the app changed nothing), for slog.SetDefault:
//
//	slog.SetDefault(fita.Logger())
//
// Fita gets what passes the SDK's LogLevel (debug outside production); the console gets what the
// previous handler let through (info, in Go's own). Call it after fita.Init.
func Logger() *slog.Logger { return std.Logger() }
