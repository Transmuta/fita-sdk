package fita

// The flags in the client: the app's call brings together the stored rules (flags_rules.go), the cohort answer
// (flags_cohort.go) and the evaluation (flags.go), and tells Fita which variant the user saw.

import (
	"context"
	"sync"
	"time"

	"fita.sh/go/internal/bridge"
)

// Flag answers whether the flag is on for the user of ctx. It answers right away, with the rules in
// memory; without them, the fallback.
func (c *Client) Flag(ctx context.Context, name string, fallback bool) (on bool) {
	if c == nil {
		return fallback
	}
	on = fallback
	defer c.guard("Flag")
	if d, _, ok := c.decide(orBackground(ctx), name); ok {
		return d.Variant == "on"
	}
	return fallback
}

// Variant answers the variant (a flag with variants) or the value (a configuration flag) for the user of
// ctx. Without the rules, the fallback.
func (c *Client) Variant(ctx context.Context, name string, fallback string) (variant string) {
	if c == nil {
		return fallback
	}
	variant = fallback
	defer c.guard("Variant")
	d, kind, ok := c.decide(orBackground(ctx), name)
	if !ok {
		return fallback
	}
	if kind == "config" {
		return d.Value
	}
	return d.Variant
}

// Ready waits for the flag rules for up to timeout. It never fails: true if they arrived.
func (c *Client) Ready(timeout time.Duration) bool {
	if c == nil {
		return false
	}
	if cfg := c.cfg.Load(); cfg == nil || cfg.dryRun {
		// when off, the rules are not coming anymore: it only counts if they had already arrived
		timeout = 0
	}
	return c.rules.wait(timeout)
}

// decide answers the flag for the user of ctx, with the flag's kind. false: without the rule, the app's fallback
// applies. After Close it decides with what it already knows, without asking Fita or sending the exposure: an app
// that is ending does not change its behavior halfway.
func (c *Client) decide(ctx context.Context, name string) (decision, string, bool) {
	cfg := c.cfg.Load()
	if c.closed.Load() {
		cfg = nil
	}
	flag := c.rules.get(name)
	if flag == nil {
		return decision{}, "", false
	}
	s := scopeFrom(ctx)
	who := s.flagContext()
	var d decision
	ok := false
	if citesCohort(flag) {
		d, ok = c.cohorts.decide(cfg, flag, who)
	}
	if !ok {
		d = evaluate(flag, who)
	}
	s.setVariant(name, d.Variant)
	traced(func(t bridge.Tracing) { t.OnFlag(ctx, name, d.Variant) })
	if id, _ := s.person(); id != "" && cfg != nil && c.exposures.first(name, id) {
		ev := eventOf(id)
		ev["type"], ev["flag"], ev["variant"] = "exposure", name, d.Variant
		c.sendEvent(ev, 1)
	}
	kind, _ := flag["kind"].(string)
	return d, kind, true
}

const (
	exposureTTL  = 24 * time.Hour
	maxExposures = 50000
)

// exposures remembers who already saw each flag: the exposure goes once a day for each user.
type exposures struct {
	mu sync.Mutex
	at map[string]time.Time
}

// first says whether this user's exposure to this flag needs to go, and marks it as sent.
func (e *exposures) first(flag, person string) bool {
	k := flag + "\x00" + person
	now := time.Now()
	e.mu.Lock()
	defer e.mu.Unlock()
	if last, seen := e.at[k]; seen && now.Sub(last) < exposureTTL {
		return false
	}
	if e.at == nil || len(e.at) > maxExposures {
		e.at = map[string]time.Time{}
	}
	e.at[k] = now
	return true
}
