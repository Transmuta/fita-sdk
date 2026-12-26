package fita

// The flag rules in memory: the client reads them from Fita from time to time (GET /v1/flags/rules), and the
// decision is made here, without waiting for the network. With Fita down, the last ones that arrived stand.

import (
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net/http"
	"net/url"
	"sync"
	"time"
)

// flagRules keeps the rules that arrived, by flag name.
type flagRules struct {
	mu      sync.RWMutex
	byName  map[string]map[string]any
	etag    string
	backoff time.Duration

	loaded     chan struct{} // closed when the first rules arrive
	loadedOnce sync.Once
}

func newFlagRules() *flagRules {
	return &flagRules{loaded: make(chan struct{})}
}

// all are the rules in memory: replace swaps the whole map, and nobody writes to one that is out.
func (r *flagRules) all() map[string]map[string]any {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.byName
}

func (r *flagRules) get(name string) map[string]any {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.byName[name]
}

// wait waits for the first rules for up to timeout.
func (r *flagRules) wait(timeout time.Duration) bool {
	select {
	case <-r.loaded:
		return true
	default:
	}
	if timeout <= 0 {
		return false
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-r.loaded:
		return true
	case <-timer.C:
		return false
	}
}

// replace swaps the rules for the ones that arrived.
func (r *flagRules) replace(rules map[string]map[string]any, etag string) {
	r.mu.Lock()
	r.byName, r.etag = rules, etag
	r.mu.Unlock()
}

// arrived: Fita answered, with new rules or saying they are the same.
func (r *flagRules) arrived() {
	r.mu.Lock()
	r.backoff = 0
	r.mu.Unlock()
	r.loadedOnce.Do(func() { close(r.loaded) })
}

// failed returns the backoff until the next attempt, which doubles on each failure.
func (r *flagRules) failed() time.Duration {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.backoff = nextBackoff(r.backoff)
	return r.backoff
}

// fetch reads the rules once and returns how long to wait until the next read.
func (r *flagRules) fetch(cfg *config, warn warnFunc) time.Duration {
	headers := map[string]string{"authorization": cfg.key.bearer(), "user-agent": userAgent}
	r.mu.RLock()
	etag := r.etag
	r.mu.RUnlock()
	if etag != "" {
		headers["if-none-match"] = etag
	}
	status, newEtag, body, err := httpGet(cfg.host+"/v1/flags/rules?env="+url.QueryEscape(cfg.env), headers)
	switch {
	case err != nil:
		return r.failed()
	case status == http.StatusNotModified:
		r.arrived()
	case status >= 200 && status < 300:
		rules, problem := parseRules(body)
		if problem == rulesUnreadable {
			return r.failed()
		}
		if problem == rulesUnknown {
			// the last rules stay, and so does the ETag of before: the next answer comes whole, and not a 304
			warn("flags:schema", "Fita sent flag rules in a format this version does not know: the last ones it understood stand. Update fita.sh/go.")
			break
		}
		r.replace(rules, newEtag)
		r.arrived()
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		warnRefused(warn, "flags")(status, "flags")
		return 5 * time.Minute
	default:
		return r.failed()
	}
	// 10% either way: processes that started together do not all ask at the same instant
	return time.Duration(float64(cfg.flagsInterval) * (0.9 + rand.Float64()*0.2))
}

type rulesProblem int

const (
	rulesFine       rulesProblem = iota
	rulesUnreadable              // not JSON: something between the app and Fita answered
	rulesUnknown                 // from a Fita newer than this version
)

// rulesSchema is the format of the rules this version knows. A Fita from before the field sends the same one.
const rulesSchema = json.Number("1")

// parseRules reads Fita's answer. A flag in a shape the SDK does not know is left out, without taking the
// others with it.
func parseRules(body []byte) (map[string]map[string]any, rulesProblem) {
	var answer any
	if decodeNumbers(body, &answer) != nil {
		return nil, rulesUnreadable
	}
	parsed, ok := answer.(map[string]any)
	if schema, has := parsed["schema"]; !ok || (has && schema != rulesSchema) {
		return nil, rulesUnknown
	}
	list, _ := parsed["flags"].([]any)
	rules := make(map[string]map[string]any, len(list))
	for _, f := range list {
		if isFlagRules(f) {
			m := f.(map[string]any)
			rules[m["key"].(string)] = m
		}
	}
	return rules, rulesFine
}

// pollRules reads the rules until Close.
func (c *Client) pollRules() {
	timer := time.NewTimer(0)
	defer timer.Stop()
	for {
		select {
		case <-c.stop:
			return
		case <-timer.C:
		}
		timer.Reset(c.fetchRules())
	}
}

// fetchRules is a read that never takes the goroutine down: a defect becomes a warning, and it tries again.
func (c *Client) fetchRules() (delay time.Duration) {
	defer func() {
		if r := recover(); r != nil {
			c.warn("internal:flags", fmt.Sprintf("internal error in the flags, the app goes on: %v", r))
			delay = defaultFlagsInterval
		}
	}()
	cfg := c.cfg.Load()
	if cfg == nil || c.closed.Load() {
		return time.Hour // closing: the stop comes first
	}
	return c.rules.fetch(cfg, c.warn)
}
