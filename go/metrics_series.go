package fita

// The aggregator: it adds each call to its series and, at the end of the period, returns one point per series.

import (
	"fmt"
	"math"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// metricLimits are the process's caps (contract/metrics.json). The tests lower them.
type metricLimits struct {
	names           int           // different names
	seriesPerMetric int           // label combinations of one name
	series          int           // label combinations in total
	forget          time.Duration // how often the combinations already seen are forgotten

	labels                                        int // labels in a series
	nameLength, labelNameLength, labelValueLength int // in characters
}

const (
	// how many different calls the redaction shortcut remembers within a period
	maxShortcuts = 5000
	// the unit, in characters
	maxUnitLength = 63
)

var defaultMetricLimits = metricLimits{
	names: 1000, seriesPerMetric: 500, series: 2000, forget: 24 * time.Hour,
	labels: 20, nameLength: 200, labelNameLength: 100, labelValueLength: 200,
}

// The buckets, by unit: the same in every language, because Fita adds the series up bucket by bucket.
var (
	secondsBounds = []float64{0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10}
	bytesBounds   = []float64{1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824}
	otherBounds   = []float64{0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000}
)

// boundsOf are the buckets of a histogram.
func boundsOf(unit string) []float64 {
	switch unit {
	case "s":
		return secondsBounds
	case "By":
		return bytesBounds
	}
	return otherBounds
}

// overflowLabels are the ones of the series that adds up what went past the cap.
var overflowLabels = []metricLabel{{"otel.metric.overflow", "true"}}

// metricDef is what holds for every series of a name: the type, the unit and the series already seen.
type metricDef struct {
	kind   metricKind
	unit   atomic.Pointer[string]
	series map[string]bool // with the aggregator's write lock
}

// unitName is the unit, or "". The first call that gives one is the one that stands.
func (d *metricDef) unitName() string {
	if u := d.unit.Load(); u != nil {
		return *u
	}
	return ""
}

// metricSeries is a series in the current period.
type metricSeries struct {
	def    *metricDef
	name   string
	labels []metricLabel

	mu     sync.Mutex
	used   bool // had a call that counted: an idle series does not go out
	value  float64
	count  uint64
	counts []uint64
	bounds []float64
}

// metricProblem is what is wrong with a call.
type metricProblem uint8

const (
	noProblem metricProblem = iota
	otherType
	negativeValue
)

// add adds up n measurements of the given value. It returns what to warn: the caller warns after releasing the lock.
func (s *metricSeries) add(value float64, o metricOptions, n uint64) metricProblem {
	problem := noProblem
	if o.kind != kindUnknown && o.kind != s.def.kind {
		problem = otherType
	}
	if o.unit != "" && s.def.unit.Load() == nil {
		unit := truncate(o.unit, maxUnitLength)
		s.def.unit.CompareAndSwap(nil, &unit)
	}
	if value < 0 && s.def.kind != kindGauge {
		return negativeValue
	}
	s.mu.Lock()
	s.used = true
	switch s.def.kind {
	case kindCounter:
		s.value = finite(s.value + value)
	case kindHistogram:
		if s.count == 0 {
			s.bounds = boundsOf(s.def.unitName())
			s.counts = make([]uint64, len(s.bounds)+1)
		}
		i := 0
		for i < len(s.bounds) && value > s.bounds[i] {
			i++
		}
		s.counts[i] += n
		s.count += n
		s.value = finite(s.value + value*float64(n))
	default:
		s.value = value
	}
	s.mu.Unlock()
	return problem
}

// finite holds a sum that went past the largest number: JSON has no infinity.
func finite(v float64) float64 {
	if v > math.MaxFloat64 {
		return math.MaxFloat64
	}
	return v
}

// metricPoint is what comes out of a series in a period. In a histogram, value is the sum.
type metricPoint struct {
	name   string
	kind   metricKind
	unit   string
	labels []metricLabel
	value  float64
	count  uint64
	counts []uint64
	bounds []float64
}

// aggregator adds up the calls of the current period.
type aggregator struct {
	policy   *policy
	warn     func(topic, message string)
	limits   metricLimits
	now      func() time.Time
	requests bool // the request metrics are on

	mu         sync.RWMutex
	defs       map[string]*metricDef
	known      int
	knownSince time.Time
	// the current period: the series, in the order they appeared, and the shortcuts of the calls already redacted
	// (nil: a call that is left out)
	order     []*metricSeries
	current   map[string]*metricSeries
	shortcuts map[string]*metricSeries
	byRequest map[requestKey]*metricSeries
}

func newAggregator(p *policy, warn func(topic, message string), limits metricLimits) *aggregator {
	a := &aggregator{policy: p, warn: warn, limits: limits, now: time.Now, defs: map[string]*metricDef{}}
	a.knownSince = a.now()
	a.restart()
	return a
}

// restart starts a period. With the write lock.
func (a *aggregator) restart() {
	a.order = nil
	a.current = map[string]*metricSeries{}
	a.shortcuts = map[string]*metricSeries{}
	a.byRequest = map[requestKey]*metricSeries{}
}

// record adds up n measurements (almost always one) of a metric.
func (a *aggregator) record(name string, value float64, labels Labels, o metricOptions, n uint64) {
	if strings.TrimSpace(name) == "" {
		return
	}
	if math.IsNaN(value) || math.IsInf(value, 0) {
		a.warn("metric:value", fmt.Sprintf("the metric %q came without a number, and was not sent.", truncate(name, 60)))
		return
	}
	var buf [256]byte
	key, short := shortcutOf(buf[:0], name, labels)
	if short {
		a.mu.RLock()
		if s, ok := a.shortcuts[string(key)]; ok {
			problem := noProblem
			if s != nil {
				problem = s.add(value, o, n)
			}
			a.mu.RUnlock()
			a.tell(s, problem, o)
			return
		}
		a.mu.RUnlock()
	}
	// the redaction runs outside the lock: it may call the String() of one of the app's types
	cleanName := truncate(a.policy.text(strings.TrimSpace(name)), a.limits.nameLength)
	cleanLabels := a.cleanLabels(labels)
	a.addSlowly(cleanName, cleanLabels, value, o, n, func(s *metricSeries) {
		if short && len(a.shortcuts) < maxShortcuts {
			a.shortcuts[string(key)] = s
		}
	})
}

// recordRequest adds up the duration of a request, in seconds.
func (a *aggregator) recordRequest(method, route string, status int, seconds float64) {
	key := requestKeyOf(method, route, status)
	o := metricOptions{kind: kindHistogram, unit: "s"}
	a.mu.RLock()
	s, ok := a.byRequest[key]
	if ok {
		problem := noProblem
		if s != nil {
			problem = s.add(seconds, o, 1)
		}
		a.mu.RUnlock()
		a.tell(s, problem, o)
		return
	}
	a.mu.RUnlock()
	a.addSlowly("http.server.request.duration", a.cleanLabels(requestLabels(key)), seconds, o, 1, func(s *metricSeries) {
		if len(a.byRequest) < maxShortcuts {
			a.byRequest[key] = s
		}
	})
}

// addSlowly is the first call of a combination in the period: it finds or creates the series, and keeps the shortcut.
func (a *aggregator) addSlowly(name string, labels []metricLabel, value float64, o metricOptions, n uint64, remember func(*metricSeries)) {
	s, problem, topic, message := func() (*metricSeries, metricProblem, string, string) {
		a.mu.Lock()
		defer a.mu.Unlock()
		s, topic, message := a.find(name, labels, o.kind)
		remember(s)
		if s == nil {
			return nil, noProblem, topic, message
		}
		return s, s.add(value, o, n), topic, message
	}()
	if topic != "" {
		a.warn(topic, message)
	}
	a.tell(s, problem, o)
}

// tell warns about what was wrong with a call.
func (a *aggregator) tell(s *metricSeries, problem metricProblem, o metricOptions) {
	if problem == noProblem {
		return
	}
	name, kind := s.name, s.def.kind.name()
	if problem == otherType {
		a.warn("metric:type:"+name, fmt.Sprintf("the metric %q is a %s, and a call asked for a %s: keeping %s.", name, kind, o.kind.name(), kind))
		return
	}
	a.warn("metric:negative:"+name, fmt.Sprintf("the metric %q (%s) does not take a negative value: the call was not counted.", name, kind))
}

// find finds the series, already redacted and within the caps, or nil. With the write lock.
func (a *aggregator) find(name string, labels []metricLabel, kind metricKind) (s *metricSeries, topic, message string) {
	def := a.defs[name]
	if def == nil {
		if len(a.defs) >= a.limits.names {
			return nil, "metric:names", fmt.Sprintf("more than %d metric names in this process: %q was not sent. What changes on every call cannot go in the name.", a.limits.names, truncate(name, 60))
		}
		if kind == kindUnknown {
			kind = kindGauge
		}
		def = &metricDef{kind: kind, series: map[string]bool{}}
		a.defs[name] = def
	}
	key := seriesKey(name, labels)
	if len(labels) > 0 && !def.series[key] {
		if len(def.series) >= a.limits.seriesPerMetric || a.known >= a.limits.series {
			fate := "the new ones add up in a single row"
			if def.kind == kindGauge {
				fate = "the new ones are not sent"
			}
			topic = "metric:series:" + name
			message = fmt.Sprintf("the metric %q went past the cap of label combinations in this process: %s. Remove the label that changes on every request.", name, fate)
			if def.kind == kindGauge {
				return nil, topic, message
			}
			labels = overflowLabels
			key = seriesKey(name, labels)
		} else {
			def.series[key] = true
			a.known++
		}
	}
	s = a.current[key]
	if s == nil {
		s = &metricSeries{def: def, name: name, labels: labels}
		a.current[key] = s
		a.order = append(a.order, s)
	}
	return s, topic, message
}

// drain returns the period's points, one per series, and the period starts over.
func (a *aggregator) drain() []metricPoint {
	a.mu.Lock()
	defer a.mu.Unlock()
	points := make([]metricPoint, 0, len(a.order))
	for _, s := range a.order {
		// whoever adds holds the read lock: here, nobody is adding
		if s.used {
			points = append(points, metricPoint{
				name: s.name, kind: s.def.kind, unit: s.def.unitName(), labels: s.labels,
				value: s.value, count: s.count, counts: s.counts, bounds: s.bounds,
			})
		}
	}
	a.restart()
	if now := a.now(); now.Sub(a.knownSince) >= a.limits.forget {
		a.knownSince = now
		a.known = 0
		for _, def := range a.defs {
			clear(def.series)
		}
	}
	return points
}
