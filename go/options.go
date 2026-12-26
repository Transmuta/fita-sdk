package fita

// What the app tells the SDK: the Init options and the data of each call.

import (
	"fmt"
	"regexp"
	"time"
)

// Fields are the fields of a log, an error or an event. Any value encoding/json would write works; what
// does not work becomes text or disappears, without an error.
type Fields = map[string]any

// Err is the error as a log's fields, under "error": its type, its message, what caused it and the code its driver
// gives. With another field, use the same name: fita.Fields{"error": err, "order": id}.
//
//	fita.Error(ctx, "charge failed", fita.Err(err))
func Err(err error) Fields {
	if err == nil {
		return nil
	}
	return Fields{"error": err}
}

// Traits say who the user is, in WithUser and in Identify.
type Traits struct {
	// Email also applies to the flag rules and goes in the user's errors.
	Email string
	// Name is never sent: Fita does not keep names.
	Name string
	// Company also applies to the flag rules.
	Company string
	// Properties are what the flag rules by property read (plan: "pro"): a text, a number or a bool. Fita does not
	// keep them, except the ones in Options.KeepProperties.
	Properties Fields
	// Device is what the flag rules by device read: mobile, tablet, desktop, app, bot or other. Without it, the one of
	// the request's User-Agent.
	Device string
}

// Options configure the SDK in Init. The environment variables (FITA_KEY, FITA_REGION, FITA_HOST,
// FITA_SERVICE, FITA_ENV, FITA_RELEASE, FITA_LOG_LEVEL, FITA_SAMPLE_RATE, FITA_METRICS, FITA_ENABLED,
// FITA_TRACE_ROUTINE, FITA_IGNORE_STATIC_ASSETS, FITA_TRACE_PROPAGATION_TARGETS) win over the code, and the paths in
// FITA_IGNORE_PATHS join the ones in it. The zero value of each field is the default.
type Options struct {
	// Key is the project's secret key (fita_br_sec_…). It is better kept in FITA_KEY.
	Key string
	// Region is the workspace's region: "br", "us" or "de". The key already tells the region, and that is the one
	// that counts: the data does not change region. If the two do not match, the SDK warns once.
	Region string
	// Service is the name of the service. Without it, OTEL_SERVICE_NAME; then, the last part of the path of the
	// main package that go build wrote into the binary (github.com/shop/checkout/cmd/api becomes "api"); and
	// only then "go".
	Service string
	// Env is the environment (default "production"). In "development", nothing goes out: the SDK writes to stderr.
	Env string
	// Release is the version of the code. Without it, the SDK looks for the commit in the variables of the most
	// common platforms, and then in what go build wrote into the binary (vcs.revision).
	Release string
	// Host is the ingest address, HTTPS only (HTTP only on the machine itself). Without it, the one of the key's
	// region.
	Host string
	// LogLevel is the minimum level of the logs: debug, info, warn or error (default info in production, and
	// debug outside it).
	LogLevel string
	// SampleRate is the fraction of the requests that become traces (0.1 = 10%), with fita.sh/go/tracing.
	// A request with an error always becomes a whole trace. Zero means no option (the one in
	// tracing.Options applies, or 1); a negative value is 0: only the traces with an error.
	SampleRate float64
	// Metrics says which metrics go: "all" (the default) sends the ones from fita.Metric, the process ones (CPU,
	// memory, goroutines, GC) and the request duration of the middlewares; "app", only the ones from fita.Metric;
	// "off", none. One point per series goes out every minute, and they count toward the plan's GB.
	Metrics string
	// Batch adjusts the batch. The default is the cap: 1 s, 500 items or 1 MB, whichever comes first.
	Batch Batch
	// Disabled turns the whole SDK off, like FITA_ENABLED=false. It is the documentation's "enabled", the other
	// way around: in Go, the zero value of a bool is false, and the SDK must start without anyone saying so.
	Disabled bool
	// Redact adjusts the redaction of what goes out.
	Redact RedactOptions
	// BeforeSend sees each item before the redaction ("log", "error" or "event", and the data). Return the
	// data (changed or not), or nil to not send it. The redaction always runs after it. It must not call
	// fita itself.
	BeforeSend func(kind string, data map[string]any) map[string]any
	// BufferBytes is the cap of the queue (default 10 MB).
	BufferBytes int
	// FlagsInterval is how often the flag rules are read (default 30 s; from 1 s to 1 h).
	FlagsInterval time.Duration
	// Burst is the cap on the logs of a loop that does not stop: 10,000 every 5 s by default. The ones over it are
	// dropped, and a log says how many. The warnings and errors count apart.
	Burst Burst
	// IgnoreErrors are texts of errors that never go: in the message, or in "Type: message".
	IgnoreErrors []string
	// IgnoreErrorPatterns are the same, as expressions.
	IgnoreErrorPatterns []*regexp.Regexp
	// Breadcrumbs adjusts the steps that go with an error: the logs and the outgoing calls (fitahttp.Transport) of its
	// request.
	Breadcrumbs Breadcrumbs
	// KeepProperties are the names of the user's properties that Fita keeps in Analytics. The others only decide flags.
	KeepProperties []string
	// IgnorePaths are paths of the app that nobody is behind, besides /health, /healthz, /ready, /readyz, /livez and
	// /metrics: a request to one of them, or under one, becomes neither a trace nor a point of the request metric.
	IgnorePaths []string
	// TraceRoutine keeps those requests, as if the list were empty.
	TraceRoutine bool
	// TraceStaticAssets keeps the requests for static files (.css, .js, images, fonts), which are also left out.
	TraceStaticAssets bool
	// TracePropagationTargets are the addresses the traceparent goes to in the outgoing calls. None by default: a host
	// (api.example.com, localhost:3001), its subdomains (*.example.com), the beginning of a URL
	// (https://api.example.com/v2) or * for every address.
	TracePropagationTargets []string
	// TracePropagationPatterns are the same, as expressions over the whole URL.
	TracePropagationPatterns []*regexp.Regexp
	// HandleSIGTERM makes the SDK wait up to 2 s for the sending when the process receives SIGTERM, and then
	// end by the signal itself, as without the SDK. Turn it on only if the app does not handle SIGTERM: with
	// signal.Notify in the app, the app decides, and defer fita.Close at the end of main sends what is left.
	HandleSIGTERM bool
}

// Format writes the options without the key: they often end up in one of the app's logs or panics, with %v or %+v.
func (o Options) Format(s fmt.State, verb rune) {
	// the same type without this method, for fmt to write the rest as usual
	type options Options
	if o.Key != "" {
		o.Key = Redacted
	}
	fmt.Fprintf(s, fmt.FormatString(s, verb), options(o))
}

// Burst is the cap on logs in a window of time, which starts with the first log. Each zero field is the default.
type Burst struct {
	// Max is how many logs go in a window (default 10,000).
	Max int
	// Period is the window (default 5 s).
	Period time.Duration
	// Disabled removes the cap.
	Disabled bool
}

// Breadcrumbs are the last 50 steps of a request before an error.
type Breadcrumbs struct {
	// Disabled leaves the errors without them.
	Disabled bool
	// FullPaths keeps the whole path of each outgoing call. Without it, what can be a secret in the path (a token, an
	// id, the path of a Slack webhook) becomes [redacted], here and in the call's span.
	FullPaths bool
}

// Batch is the batch: the SDK gathers and sends in one go, whichever comes first. Each zero field is the
// default, which is also the cap for the items and the bytes. A value out of range becomes the limit, and the
// SDK warns once.
type Batch struct {
	// Interval is how long the SDK waits to gather items (default 1 s; from 100 ms to 60 s).
	Interval time.Duration
	// MaxItems is the maximum number of items in a request (default and cap 500).
	MaxItems int
	// MaxBytes is the maximum number of bytes in a request, before gzip (default and cap 1 MB, minimum 1 KB).
	MaxBytes int
}
