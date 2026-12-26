package fita

// What Init decides on its own: the service name, the region, the sampling and the batch.

import (
	"fmt"
	"math"
	"path"
	"runtime/debug"
	"strconv"
	"strings"
	"time"
)

const (
	defaultInterval = time.Second
	minInterval     = 100 * time.Millisecond
	maxInterval     = 60 * time.Second
	defaultItems    = 500
	defaultBytes    = 1024 * 1024
	minBytes        = 1024
)

// regions are Fita's today.
var regions = map[string]bool{"br": true, "us": true, "de": true}

// discoveredService is the service name the binary tells: the last part of the main package's path
// (github.com/shop/checkout/cmd/api becomes "api"), or of the main module's. Without it (go run of a
// loose file, the tests), "".
func discoveredService() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return ""
	}
	return serviceFromPaths(info.Path, info.Main.Path)
}

// serviceFromPaths is the name given by the first path that has one.
func serviceFromPaths(paths ...string) string {
	for _, p := range paths {
		p = strings.Trim(strings.TrimSpace(p), "/")
		if p == "" || p == "command-line-arguments" {
			continue
		}
		name := path.Base(p)
		// the major version suffix (github.com/shop/checkout/v2) is not the name
		if len(name) > 1 && name[0] == 'v' && strings.Trim(name[1:], "0123456789") == "" {
			if parent := path.Dir(p); parent != "." && parent != "/" {
				name = path.Base(parent)
			}
		}
		if name != "" && name != "." && !strings.HasSuffix(name, ".test") {
			return truncate(name, 128)
		}
	}
	return ""
}

// checkRegion checks the requested region against the key's. The key's always stands: the data does not change
// region. It returns the warning, if any.
func checkRegion(asked string, k key) string {
	asked = strings.ToLower(strings.TrimSpace(asked))
	switch {
	case asked == "":
		return ""
	case !regions[asked]:
		return fmt.Sprintf("the region %q does not exist (br, us or de): using the key's, %s.", asked, k.Region)
	case asked != k.Region:
		return fmt.Sprintf("the requested region is %s, but the key belongs to the region %s: using the key's, and the data does not leave its region.", asked, k.Region)
	}
	return ""
}

// sampleRate decides the sampling of Init: FITA_SAMPLE_RATE wins over the option. ok is false with neither of
// them, and then the tracing package's applies.
func sampleRate(raw string, option float64) (rate float64, ok bool, problem string) {
	if raw != "" {
		v, err := strconv.ParseFloat(raw, 64)
		if err == nil && !math.IsNaN(v) && !math.IsInf(v, 0) {
			rate = math.Min(1, math.Max(0, v))
			return rate, true, outside("FITA_SAMPLE_RATE", v, rate)
		}
		problem = fmt.Sprintf("FITA_SAMPLE_RATE=%q is not a number from 0 to 1, and was ignored.", raw)
	}
	if option == 0 || math.IsNaN(option) {
		return 0, false, problem
	}
	rate = math.Min(1, math.Max(0, option))
	if problem == "" {
		problem = outside("SampleRate", option, rate)
	}
	return rate, true, problem
}

// outside says what became of a rate out of range: someone who writes 10 for 10% gets every trace.
func outside(name string, given, used float64) string {
	if given == used {
		return ""
	}
	return fmt.Sprintf("%s goes from 0 to 1, and %v is outside: using %v (0.1 is 10%%).", name, given, used)
}

// batchLimits puts the batch within range. It returns the batch and the warnings about what changed.
func batchLimits(b Batch) (Batch, []string) {
	var warnings []string
	out := Batch{Interval: defaultInterval, MaxItems: defaultItems, MaxBytes: defaultBytes}
	switch {
	case b.Interval == 0:
	case b.Interval < minInterval:
		out.Interval = minInterval
		warnings = append(warnings, fmt.Sprintf("Batch.Interval of %s is too short: using %s.", b.Interval, minInterval))
	case b.Interval > maxInterval:
		out.Interval = maxInterval
		warnings = append(warnings, fmt.Sprintf("Batch.Interval of %s is too long: using %s.", b.Interval, maxInterval))
	default:
		out.Interval = b.Interval
	}
	switch {
	case b.MaxItems == 0:
	case b.MaxItems < 1:
		out.MaxItems = 1
		warnings = append(warnings, fmt.Sprintf("Batch.MaxItems of %d is not valid: using 1.", b.MaxItems))
	case b.MaxItems > defaultItems:
		warnings = append(warnings, fmt.Sprintf("Batch.MaxItems of %d is over the cap: using %d.", b.MaxItems, defaultItems))
	default:
		out.MaxItems = b.MaxItems
	}
	switch {
	case b.MaxBytes == 0:
	case b.MaxBytes < minBytes:
		out.MaxBytes = minBytes
		warnings = append(warnings, fmt.Sprintf("Batch.MaxBytes of %d is too small: using %d.", b.MaxBytes, minBytes))
	case b.MaxBytes > defaultBytes:
		warnings = append(warnings, fmt.Sprintf("Batch.MaxBytes of %d is over the cap: using %d (1 MB).", b.MaxBytes, defaultBytes))
	default:
		out.MaxBytes = b.MaxBytes
	}
	return out, warnings
}
