package fita

// The client's configuration: what Init reads from the environment and from Options, only once. The environment
// variable wins over the code, so whoever operates the app can change it without recompiling. A value that is no
// good becomes a warning, never an error: without a key or a secure address, the SDK does not start, and the app goes on.

import (
	"fmt"
	"os"
	"runtime/debug"
	"strings"
	"time"
)

const (
	defaultFlagsInterval = 30 * time.Second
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
	if len(p.refused) > 0 {
		warn("init:allow", fmt.Sprintf("Redact.Allow does not release %s: password, token, key, authorization and cookie never leave the app.", strings.Join(p.refused, ", ")))
	}
	rate, rateSet, rateProblem := sampleRate(env("FITA_SAMPLE_RATE"), o.SampleRate)
	if rateProblem != "" {
		warn("init:sample", rateProblem)
	}
	batch, batchWarnings := batchLimits(o.Batch)
	for i, w := range batchWarnings {
		warn(fmt.Sprintf("init:batch:%d", i), w)
	}
	serverName, _ := os.Hostname()
	return &config{
		key:           k.seal(),
		host:          host,
		service:       first(env("FITA_SERVICE"), o.Service, env("OTEL_SERVICE_NAME"), discoveredService(), "go"),
		env:           environment,
		release:       findRelease(o.Release),
		minLevel:      level,
		dryRun:        environment == "development",
		beforeSend:    o.BeforeSend,
		policy:        p,
		flagsInterval: positiveOr(o.FlagsInterval, defaultFlagsInterval),
		serverName:    serverName,
		sampleRate:    rate,
		sampleSet:     rateSet,
		batch:         batch,
		buffer:        positiveOr(o.BufferBytes, defaultBuffer),
	}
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
