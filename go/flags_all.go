package fita

// Every flag decided at once, for a page to start with them instead of waiting for the network.

import (
	"context"
	"encoding/json"
)

// FlagDecision is what the user gets in a flag: the variant and its value.
type FlagDecision struct {
	Variant string `json:"variant"`
	Value   string `json:"value"`
}

// AllFlags is every flag decided for the user of ctx, without counting that they saw it. It includes the ones that are
// only the server's: to write them in a page, use BrowserFlags.
func (c *Client) AllFlags(ctx context.Context) map[string]FlagDecision {
	return c.decideAll(ctx, "AllFlags", false)
}

// BrowserFlags is AllFlags with only the flags that Fita marks for the browser.
func (c *Client) BrowserFlags(ctx context.Context) map[string]FlagDecision {
	return c.decideAll(ctx, "BrowserFlags", true)
}

func (c *Client) decideAll(ctx context.Context, name string, browser bool) (out map[string]FlagDecision) {
	out = map[string]FlagDecision{}
	if c == nil {
		return out
	}
	defer c.guard(name)
	c.early("fita." + name)
	rules := c.rules.all()
	if browser && len(rules) > 0 && !anyMarked(rules) {
		c.warn("browser-flags", "this Fita does not say which flags the browser may see: BrowserFlags gives none, so no flag meant for the server shows in the page.")
		return out
	}
	who := whoIn(ctx)
	for key, flag := range rules {
		if visible, _ := flag["client_side"].(bool); browser && !visible {
			continue
		}
		d, _ := c.decideFor(flag, who)
		out[key] = FlagDecision(d)
	}
	return out
}

func anyMarked(rules map[string]map[string]any) bool {
	for _, flag := range rules {
		if _, marked := flag["client_side"]; marked {
			return true
		}
	}
	return false
}

// HTMLJSON is the value as JSON that can go inside a page's HTML, in a script or an attribute: <, > and & go as their
// escapes, so that no value can close the tag. What JSON cannot say becomes null. In html/template, which escapes on
// its own, pass the value itself.
func HTMLJSON(v any) (out string) {
	defer func() {
		if recover() != nil {
			out = "null"
		}
	}()
	raw, err := json.Marshal(v)
	if err != nil {
		return "null"
	}
	return string(raw)
}
