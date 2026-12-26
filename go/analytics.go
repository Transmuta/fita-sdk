package fita

// Analytics: who the user is (Identify), what they did (Track) and the flag they saw (the exposure, in
// flags_client.go), for /v1/events.

import (
	"context"
	"maps"
	"time"
)

// The caps of /v1/events, in characters.
const (
	maxPersonID  = 128
	maxVisitorID = 64
	maxEventName = 200
)

// Identify says who the user is, for Analytics: the email, the company and the properties in KeepProperties. Inside the
// WithUser of the same user, all of them also apply to the flags.
func (c *Client) Identify(ctx context.Context, id string, traits Traits) {
	if c == nil {
		return
	}
	defer c.guard("Identify")
	c.early("fita.Identify")
	if id = personID(id); id == "" {
		c.warn("identify", "Identify needs the user's id: nothing was sent.")
		return
	}
	traits = readTraits(traits)
	scopeFrom(ctx).identify(id, traits)
	var keep []string
	if cfg := c.cfg.Load(); cfg != nil {
		keep = cfg.keep
	}
	ev := eventOf(id)
	ev["type"], ev["traits"] = "identify", keptTraits(traits, keep)
	c.sendEvent(ev, 2)
}

// Track sends an event of your own. The revenue property, in BRL, becomes revenue.
func (c *Client) Track(ctx context.Context, event string, properties Fields) {
	if c == nil || event == "" {
		return
	}
	defer c.guard("Track")
	c.early("fita.Track")
	props := map[string]any{}
	maps.Copy(props, properties)
	ev := map[string]any{"visitor_id": "server", "session_id": "server"}
	if id, _ := scopeFrom(ctx).person(); id != "" {
		ev = eventOf(id)
	}
	ev["type"], ev["name"], ev["properties"] = "event", truncate(event, maxEventName), props
	// the page is the route's template (/orders/{id}), never the address
	if route := contextFrom(ctx).route(); route != "" {
		ev["path"] = route
	}
	c.sendEvent(ev, 2)
}

// sendEvent puts an event in the queue, with the environment and the time.
func (c *Client) sendEvent(data map[string]any, priority int) {
	cfg := c.cfg.Load()
	if cfg == nil {
		return
	}
	data["env"] = cfg.env
	data["dt"] = nowISO(time.Now())
	c.enqueue("events", "event", data, priority, itemJSON)
}

// eventOf starts a user's event. Server-side Analytics has no device and no session: the device is the user
// itself, and the session is the server.
func eventOf(id string) map[string]any {
	return map[string]any{"person_id": truncate(id, maxPersonID), "visitor_id": truncate(id, maxVisitorID), "session_id": "server"}
}

// truncate cuts a text at n characters (and not bytes, which would split an accented letter in half).
func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	count := 0
	for i := range s {
		if count == n {
			return s[:i]
		}
		count++
	}
	return s
}
