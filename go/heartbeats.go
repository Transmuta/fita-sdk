package fita

// Heartbeats (contract/heartbeats.json): "the job ran" (or failed), for the heartbeat with this slug in Monitors. It
// goes as Sentry's check-in, in the queue of the errors. Fita only marks a heartbeat whose option to accept the
// check-in is on.

import (
	"fmt"
	"math"
	"strings"
	"time"
	"unicode/utf8"
)

const maxSlug = 128

// HeartbeatOption is what Heartbeat takes on top: Failed and Took.
type HeartbeatOption interface{ heartbeatOption() }

type heartbeatFailed struct{}

func (heartbeatFailed) heartbeatOption() {}

type heartbeatTook time.Duration

func (heartbeatTook) heartbeatOption() {}

// Failed says that the job did not go well: the heartbeat opens an incident right away.
var Failed HeartbeatOption = heartbeatFailed{}

// Took says how long the job ran.
func Took(d time.Duration) HeartbeatOption { return heartbeatTook(d) }

// Heartbeat says that the job of the heartbeat with this slug ran, or failed with fita.Failed.
func (c *Client) Heartbeat(slug string, options ...HeartbeatOption) {
	if c == nil {
		return
	}
	defer c.guard("Heartbeat")
	c.early("fita.Heartbeat")
	status, took := "ok", time.Duration(-1)
	for _, o := range options {
		switch x := o.(type) {
		case heartbeatFailed:
			status = "error"
		case heartbeatTook:
			took = time.Duration(x)
		}
	}
	c.checkIn(slug, status, took)
}

// WithHeartbeat runs the job and says how it went, with how long it took: an error or a panic is a failure. It returns
// the job's error, and the panic goes on.
func (c *Client) WithHeartbeat(slug string, job func() error) error {
	if job == nil {
		return nil
	}
	if c == nil {
		return job()
	}
	started, status := time.Now(), "error"
	defer func() {
		defer c.guard("WithHeartbeat")
		c.early("fita.WithHeartbeat")
		c.checkIn(slug, status, time.Since(started))
	}()
	err := job()
	if err == nil {
		status = "ok"
	}
	return err
}

// checkIn puts the check-in in the queue. took below zero: how long is not known.
func (c *Client) checkIn(slug, status string, took time.Duration) {
	cfg := c.cfg.Load()
	if cfg == nil || c.closed.Load() {
		return
	}
	slug = strings.TrimSpace(slug)
	if slug == "" || utf8.RuneCountInString(slug) > maxSlug {
		c.warn("heartbeat", fmt.Sprintf("Heartbeat needs the heartbeat's slug, up to %d characters: nothing was sent.", maxSlug))
		return
	}
	if cfg.dryRun {
		c.print(fmt.Sprintf("(development, not sent) check-in %s %s", slug, status))
		return
	}
	body := map[string]any{"check_in_id": eventID(), "monitor_slug": slug, "status": status, "environment": cfg.env}
	if cfg.release != "" {
		body["release"] = cfg.release
	}
	if took >= 0 {
		body["duration"] = math.Round(took.Seconds()*1000) / 1000
	}
	header := map[string]any{"sent_at": nowISO(time.Now()), "sdk": sdkInfo}
	payload, err := jsonLines(header, map[string]any{"type": "check_in"}, body)
	if err != nil {
		c.warn("encode:check-in", fmt.Sprintf("could not write the check-in as JSON: %v", err))
		return
	}
	_ = c.lanes["errors"].push(payload, 3)
}
