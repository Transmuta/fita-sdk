package fita

// The client's configuration: what Init reads from the environment and from Options, only once. The environment
// variable wins over the code, so whoever operates the app can change it without recompiling. A value that is no
// good becomes a warning, never an error: without a key or a secure address, the SDK does not start, and the app goes on.

import (
	"fmt"
	"os"
	"runtime/debug"
	"slices"
	"strings"
	"time"
)

const (
	defaultFlagsInterval = 30 * time.Second
	minFlagsInterval     = time.Second
	maxFlagsInterval     = time.Hour
	defaultBuffer        = 10 * 1024 * 1024
)

var (
	// the log levels, from lowest to highest; it is also the item's priority in the queue
	levels = map[string]int{"debug": 0, "info": 1, "warn": 2, "error": 3}

	// where the most common platforms keep the deployed commit
	releaseVars = []string{
		"RENDER_GIT_COMMIT", "RAILWAY_GIT_COMMIT_SHA", "HEROKU_SLUG_COMMIT", "SOURCE_VERSION",
		"VERCEL_GIT_COMMIT_SHA", "GITHUB_SHA", "CI_COMMIT_SHA", "K_REVISION",
	}
)

// config is the configuration of a running client. It does not change after Init, so it is read without a lock.
type config struct {
	key           sealedKey
	host          string
	service       string
	env           string
	release       string
	minLevel      int
	dryRun        bool // in development: writes to stderr, and nothing goes out
	beforeSend    func(string, map[string]any) map[string]any
	policy        *policy
	flagsInterval time.Duration
	serverName    string
	sampleRate    float64
	sampleSet     bool // false: no SampleRate, so the tracing package's one applies
	batch         Batch
	buffer        int // the cap of the logs queue, in bytes; the others get a quarter of it
	burstMax      int // 0: no cap
	burstPeriod   time.Duration
	ignoreErrors  ignoreRules
	breadcrumbs   Breadcrumbs
	keep          []string // the user's properties that Identify sends
	ignorePaths   []string
	ignoreStatic  bool
	targets       []target
}

func env(name string) string {
	return strings.TrimSpace(os.Getenv(name))
}

// first is the first text that is not empty.
func first(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

// newConfig puts the environment and the options together. It returns nil, after warning why, when the SDK cannot start.
func newConfig(o Options, warn warnFunc) *config {
	k, problem := parseKey(first(env("FITA_KEY"), o.Key))
	if problem != "" {
		warn("init:key", problem+": the SDK does not start. Set FITA_KEY to the project's secret key.")
		return nil
	}
	if k.Kind == "public" {
		warn("init:public", "on the server, use the secret key (fita_…_sec_…): the public one only sends events and reads flags, and the logs and errors will be rejected.")
	}
	if problem := checkRegion(first(env("FITA_REGION"), o.Region), k); problem != "" {
		warn("init:region", problem)
	}
	host := regionHost(k.Region)
	if raw := first(env("FITA_HOST"), o.Host); raw != "" {
		host = safeHost(raw)
	}
	if host == "" {
		warn("init:host", "the host must be HTTPS (HTTP only for localhost): the key cannot cross the network unencrypted. The SDK does not start.")
		return nil
	}
	environment := first(env("FITA_ENV"), o.Env, "production")
	level := minLevel(first(env("FITA_LOG_LEVEL"), o.LogLevel), environment, warn)
	p := makePolicy(o.Redact)
	if len(p.released) > 0 {
		warn("init:allow", fmt.Sprintf("Redact.Allow lets %s through: the value goes to Fita in the clear.", strings.Join(p.released, ", ")))
	}
	rate, rateSet, rateProblem := sampleRate(env("FITA_SAMPLE_RATE"), o.SampleRate)
	if rateProblem != "" {
		warn("init:sample", rateProblem)
	}
	batch, batchWarnings := batchLimits(o.Batch)
	for i, w := range batchWarnings {
		warn(fmt.Sprintf("init:batch:%d", i), w)
	}
	keepRoutine, set := readSwitch("FITA_TRACE_ROUTINE", env("FITA_TRACE_ROUTINE"), warn)
	if !set {
		keepRoutine = o.TraceRoutine
	}
	ignoreStatic, set := readSwitch("FITA_IGNORE_STATIC_ASSETS", env("FITA_IGNORE_STATIC_ASSETS"), warn)
	if !set {
		ignoreStatic = !o.TraceStaticAssets
	}
	burstMax, burstPeriod := burstLimits(o.Burst, warn)
	release := findRelease(o.Release)
	if release == "" && environment != "development" {
		warn("init:release", "no release: set FITA_RELEASE to this deploy's commit (or Release in fita.Init), so Fita can tell which deploy an error started in. go build also writes the commit into the binary when it runs inside the git repository.")
	}
	serverName, _ := os.Hostname()
	return &config{
		key:           k.seal(),
		host:          host,
		service:       first(env("FITA_SERVICE"), o.Service, env("OTEL_SERVICE_NAME"), discoveredService(), "go"),
		env:           environment,
		release:       release,
		minLevel:      level,
		dryRun:        environment == "development",
		beforeSend:    o.BeforeSend,
		policy:        p,
		flagsInterval: flagsInterval(o.FlagsInterval, warn),
		serverName:    serverName,
		sampleRate:    rate,
		sampleSet:     rateSet,
		batch:         batch,
		buffer:        bufferBytes(o.BufferBytes, warn),
		burstMax:      burstMax,
		burstPeriod:   burstPeriod,
		ignoreErrors:  readIgnoreErrors(o.IgnoreErrors, o.IgnoreErrorPatterns, warn),
		breadcrumbs:   o.Breadcrumbs,
		keep:          keepNames(o.KeepProperties),
		ignorePaths:   ignoredPaths(append(slices.Clone(o.IgnorePaths), splitList(env("FITA_IGNORE_PATHS"))...), keepRoutine),
		ignoreStatic:  ignoreStatic,
		targets:       readTargets(env("FITA_TRACE_PROPAGATION_TARGETS"), o.TracePropagationTargets, o.TracePropagationPatterns, warn),
	}
}

// flagsInterval puts the interval within range: each read is a request to Fita.
func flagsInterval(asked time.Duration, warn warnFunc) time.Duration {
	if asked == 0 {
		return defaultFlagsInterval
	}
	value := min(maxFlagsInterval, max(minFlagsInterval, asked))
	if value != asked {
		warn("init:flags", fmt.Sprintf("FlagsInterval goes from %s to %s: using %s.", minFlagsInterval, maxFlagsInterval, value))
	}
	return value
}

func bufferBytes(asked int, warn warnFunc) int {
	if asked < 0 {
		warn("init:buffer", fmt.Sprintf("BufferBytes of %d is not valid: using %d (10 MB).", asked, defaultBuffer))
	}
	return positiveOr(asked, defaultBuffer)
}

func positiveOr[T ~int | ~int64](value, fallback T) T {
	if value > 0 {
		return value
	}
	return fallback
}

// minLevel is the minimum level of the logs: the one asked for, or info in production and debug outside it.
func minLevel(asked, environment string, warn warnFunc) int {
	fallback := "debug"
	if environment == "production" {
		fallback = "info"
	}
	name := strings.ToLower(first(asked, fallback))
	level, ok := levels[name]
	if !ok {
		warn("init:level", fmt.Sprintf("the level %q does not exist (debug, info, warn or error): using %s.", name, fallback))
		return levels[fallback]
	}
	return level
}

// findRelease is the version of the code: FITA_RELEASE, the option, the commit the platform reports or the one
// go build wrote into the binary.
func findRelease(option string) string {
	release := first(env("FITA_RELEASE"), option)
	for _, name := range releaseVars {
		release = first(release, env(name))
	}
	return first(release, vcsRevision())
}

// vcsRevision is the commit go build wrote into the binary (vcs.revision), when it was compiled inside a
// git repository.
func vcsRevision() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return ""
	}
	for _, s := range info.Settings {
		if s.Key == "vcs.revision" {
			return s.Value
		}
	}
	return ""
}
