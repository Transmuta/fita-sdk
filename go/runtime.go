package fita

// The process metrics, with OpenTelemetry's names: the CPU, the memory, the goroutines and the GC
// pauses. Only what the standard library already measures, read once per sending, without stopping the program
// (runtime/metrics does not stop it; runtime.ReadMemStats would).
//
// The machine's (system.*) are left out: inside a container, the process sees the host's CPU and memory, and
// each app would send the numbers of the whole machine as if they were its own. The collector, which runs on the
// machine, is the one that sends them.

import (
	"math"
	"os"
	"runtime"
	"runtime/metrics"
	"strconv"
	"strings"
	"time"
)

const (
	gcPauses      = "/sched/pauses/total/gc:seconds"
	memoryTotal   = "/memory/classes/total:bytes"
	memoryReturns = "/memory/classes/heap/released:bytes"
)

// runtimeMetrics keeps the last reading, so that the CPU and the pauses go out as the difference.
type runtimeMetrics struct {
	at      time.Time
	cpu     time.Duration
	samples []metrics.Sample
	pauses  []uint64
}

func newRuntimeMetrics() *runtimeMetrics {
	r := &runtimeMetrics{at: time.Now(), samples: []metrics.Sample{{Name: gcPauses}, {Name: memoryTotal}, {Name: memoryReturns}}}
	r.cpu, _ = processCPU()
	metrics.Read(r.samples)
	if h := r.histogram(); h != nil {
		r.pauses = append(r.pauses, h.Counts...)
	}
	return r
}

func (r *runtimeMetrics) histogram() *metrics.Float64Histogram {
	if r.samples[0].Value.Kind() != metrics.KindFloat64Histogram {
		return nil // another version of Go, without this measurement
	}
	return r.samples[0].Value.Float64Histogram()
}

func (r *runtimeMetrics) read(a *aggregator) {
	gauge := func(name string, value float64, unit string) {
		a.record(name, value, nil, metricOptions{kind: kindGauge, unit: unit}, 1)
	}
	now := time.Now()
	if cpu, ok := processCPU(); ok {
		// GOMAXPROCS already follows the container's CPU limit
		if elapsed := now.Sub(r.at).Seconds() * float64(runtime.GOMAXPROCS(0)); elapsed > 0 {
			gauge("process.cpu.utilization", min(1, max(0, (cpu-r.cpu).Seconds()/elapsed)), "1")
		}
		r.cpu = cpu
	}
	r.at = now
	if rss, ok := processMemory(); ok {
		gauge("process.memory.usage", rss, "By")
	}
	gauge("go.goroutine.count", float64(runtime.NumGoroutine()), "")

	metrics.Read(r.samples)
	if total, back := r.samples[1].Value, r.samples[2].Value; total.Kind() == metrics.KindUint64 && back.Kind() == metrics.KindUint64 {
		gauge("go.memory.used", float64(total.Uint64()-back.Uint64()), "By")
	}
	h := r.histogram()
	if h == nil {
		return
	}
	if len(r.pauses) != len(h.Counts) {
		r.pauses = make([]uint64, len(h.Counts))
	}
	for i, total := range h.Counts {
		if n := total - r.pauses[i]; n > 0 {
			a.record("go.gc.duration", middle(h.Buckets[i], h.Buckets[i+1]), nil, metricOptions{kind: kindHistogram, unit: "s"}, n)
		}
		r.pauses[i] = total
	}
}

// middle is the value of one of the runtime's buckets, which only count how many pauses fell in them. The buckets
// are narrow (at most 25% wide), and the ones at the ends lack one of the sides.
func middle(low, high float64) float64 {
	switch {
	case math.IsInf(low, -1):
		return max(0, high)
	case math.IsInf(high, 1):
		return max(0, low)
	}
	return max(0, (low+high)/2)
}

// processMemory is the resident memory, from Linux's /proc. The standard library does not give it on other
// systems, and there the metric is not sent.
func processMemory() (float64, bool) {
	raw, err := os.ReadFile("/proc/self/statm")
	if err != nil {
		return 0, false
	}
	fields := strings.Fields(string(raw))
	if len(fields) < 2 {
		return 0, false
	}
	pages, err := strconv.ParseUint(fields[1], 10, 64)
	if err != nil || pages == 0 {
		return 0, false
	}
	return float64(pages) * float64(os.Getpagesize()), true
}
