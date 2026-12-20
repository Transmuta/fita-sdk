// Package hook is the main package's door for the integrations (fitahttp, fitasql, fitazap,
// fitazerolog, fitagin, fitaecho), which live in other packages and in other modules and need parts
// that fita does not export: the request scope, the panic sent only once and the log with the
// right origin. fita fills in the functions in its init; each integration imports fita, and so they
// are never empty when an integration runs.
//
// Changing a signature here breaks the published integrations: only add to it.
package hook

import (
	"context"
	"time"
)

var (
	// Request returns ctx with the request scope (the same ctx, if it already has one).
	Request func(ctx context.Context) context.Context
	// Panic sends a request's panic, only once per request.
	Panic func(ctx context.Context, v any, mechanism string)
	// PanicText is the text of a panic value, for the span status: an object comes out already without what cannot go.
	PanicText func(v any) string
	// Error sends the error that the framework turned into a 5xx, only once (if the app already sent the same
	// error with CaptureError, it does not go again).
	Error func(ctx context.Context, err error, mechanism string)
	// Log sends a log from a logging library, with the origin (zap, zerolog) and the time of the record.
	Log func(ctx context.Context, level, message string, fields map[string]any, origin string, when time.Time)
	// LogEnabled says whether the level goes out to Fita (the SDK is on and the level is above the minimum).
	LogEnabled func(level string) bool
	// Fields are the fields ctx puts in a log: user_id, flag.<name>, trace_id and span_id.
	Fields func(ctx context.Context) map[string]any
	// Flush sends what is in the queue and waits, for up to timeout, when the process is about to end.
	Flush func(timeout time.Duration) bool
	// MeasuresRequests says whether the request duration is on.
	MeasuresRequests func() bool
	// RequestDuration adds up the duration of a request: the route template ("" if the app does not give it, and
	// never the address) and the status (0: the caller gave up before the response).
	RequestDuration func(method, route string, status int, took time.Duration)
)
