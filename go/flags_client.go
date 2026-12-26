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
	c.early("fita.Flag")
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
	c.early("fita.Variant")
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
	flag := c.rules.get(name)
	if flag == nil {
		return decision{}, "", false
	}
	s := scopeFrom(ctx)
	d, final := c.decideFor(flag, whoIn(ctx))
	s.setVariant(name, d.Variant)
	traced(func(t bridge.Tracing) { t.OnFlag(ctx, name, d.Variant) })
	// an answer that is about to change does not count: the experiment would keep the user in the wrong variant
	if id, _ := s.person(); id != "" && final && c.asking() != nil && c.exposures.first(name, id, d.Variant) {
		ev := eventOf(id)
		ev["type"], ev["flag"], ev["variant"] = "exposure", name, d.Variant
		c.sendEvent(ev, 1)
	}
	kind, _ := flag["kind"].(string)
	return d, kind, true
}

// whoIn is the user of ctx as the flags read it.
func whoIn(ctx context.Context) map[string]any {
	id, traits := scopeFrom(ctx).person()
	return flagContext(id, traits, contextFrom(ctx).device())
}

// asking is the configuration while Fita can still be asked, or nil.
func (c *Client) asking() *config {
	if c.closed.Load() {
		return nil
	}
	return c.cfg.Load()
}

// decideFor decides the flag. final is false while Fita has not said the user's cohorts, and the answer may change.
func (c *Client) decideFor(flag, who map[string]any) (d decision, final bool) {
	if citesCohort(flag) {
		d, answered, known := c.cohorts.decide(c.asking(), flag, who)
		if !answered {
			d = evaluate(flag, who)
		}
		return d, known
	}
	return evaluate(flag, who), true
}

const (
	exposureTTL  = 24 * time.Hour
	maxExposures = 50000
)

// exposures remembers who already saw each variant: the exposure goes once a day for each flag, user and variant.
type exposures struct {
	mu sync.Mutex
	at map[string]time.Time
}

// first says whether this user's exposure to this variant needs to go, and marks it as sent.
func (e *exposures) first(flag, person, variant string) bool {
	k := flag + "\x00" + person + "\x00" + variant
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
