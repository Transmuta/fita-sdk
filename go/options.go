package fita

// What the app tells the SDK: the Init options and the data of each call.

import (
	"fmt"
	"time"
)

// Fields are the fields of a log, an error or an event. Any value encoding/json would write works; what
// does not work becomes text or disappears, without an error.
type Fields = map[string]any

// Traits say who the user is in Identify.
type Traits struct {
	// Email also applies to the flag rules and goes in the user's errors.
	Email string
	// Name is not sent to Fita today: only the email and the company are.
	Name string
	// Company also applies to the flag rules.
	Company string
}

// Options configure the SDK in Init. The environment variables (FITA_KEY, FITA_REGION, FITA_HOST,
// FITA_SERVICE, FITA_ENV, FITA_RELEASE, FITA_LOG_LEVEL, FITA_SAMPLE_RATE, FITA_METRICS, FITA_ENABLED)
// win over the code. The zero value of each field is the default.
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
	// FlagsInterval is how often the flag rules are read (default 30 s).
	FlagsInterval time.Duration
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
