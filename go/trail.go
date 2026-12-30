package fita

// The breadcrumbs (contract/breadcrumbs.json): the last steps of a request before an error, which go along with it in
// Sentry's format. They belong to the request, never to the process: one trail for everything would put one user's
// steps on another user's error.

import (
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"fita.sh/go/internal/secrets"
)

const (
	maxCrumbs    = 50
	maxCrumbText = 300
)

// crumbLevel is the level of a step in Sentry's words.
var crumbLevel = map[string]string{"debug": "debug", "info": "info", "warn": "warning", "error": "error"}

// trail keeps the last steps of a request, in a ring.
type trail struct {
	mu    sync.Mutex
	items []map[string]any
	next  int // where the next one goes, once the ring is full
}

func (t *trail) add(step map[string]any) {
	step["timestamp"] = float64(time.Now().UnixMicro()) / 1e6
	t.mu.Lock()
	defer t.mu.Unlock()
	if len(t.items) < maxCrumbs {
		t.items = append(t.items, step)
		return
	}
	t.items[t.next] = step
	t.next = (t.next + 1) % maxCrumbs
}

// values are the steps, oldest first.
func (t *trail) values() []any {
	t.mu.Lock()
	defer t.mu.Unlock()
	out := make([]any, 0, len(t.items))
	for i := range t.items {
		out = append(out, t.items[(t.next+i)%len(t.items)])
	}
	return out
}

// logStep is a log as a step: the level and the message, and none of its fields. What a driver wrote in the message is
// hidden first: in one line and cut, a password would lose the @ that ends it, and Postgres's lines the break that starts
// them, and the redaction before sending would let them through. logger says when the text is an ORM's query.
func (p *policy) logStep(level, message, logger string) map[string]any {
	k := known{query: isQueryLogger(logger)}
	message = p.around(truncate(message, maxString), func(s string) string { return hideDriverText(s, k) })
	return map[string]any{"category": "log", "level": crumbLevel[level], "message": shortText(message)}
}

// callStep is an outgoing request as a step. status 0: there was no response.
func callStep(method, address string, status int) map[string]any {
	data := map[string]any{"method": method, "url": address}
	if status > 0 {
		data["status_code"] = status
	}
	return map[string]any{"category": "http", "type": "http", "data": data}
}

// shortText is the text in one line, up to the cap of a step.
func shortText(s string) string {
	// a message can have megabytes, and only its beginning is read
	const enough = maxCrumbText * 16
	if len(s) > enough {
		s = strings.ToValidUTF8(s[:enough], "")
	}
	// only what ends a value for the redaction, which comes later: another space made plain would end it too
	s = strings.Join(strings.FieldsFunc(s, func(r rune) bool { return r < utf8.RuneSelf && secrets.EndsValue(byte(r)) }), " ")
	if utf8.RuneCountInString(s) > maxCrumbText {
		return truncate(s, maxCrumbText-1) + "…"
	}
	return s
}

// The hosts that carry the secret in the path; *. takes the subdomains.
var secretHosts = []string{
	"hooks.slack.com", "discord.com", "discordapp.com", "api.telegram.org", "webhook.office.com",
	"*.webhook.office.com", "outlook.office.com",
}

func isSecretHost(host string) bool {
	for _, h := range secretHosts {
		if host == h || (h[0] == '*' && strings.HasSuffix(host, h[1:])) {
			return true
		}
	}
	return false
}

// isSecretSegment says whether a piece of the path can carry a secret: a token, a key, an e-mail, an id.
func isSecretSegment(s string) bool {
	if len(s) >= 32 || strings.ContainsAny(s, "@:") || strings.Contains(s, "%40") {
		return true
	}
	return len(s) >= 16 && strings.ContainsAny(s, "0123456789") &&
		strings.ContainsFunc(s, func(r rune) bool { return r|0x20 >= 'a' && r|0x20 <= 'z' })
}

// cleanAddress is an absolute address as a step carries it: without the query, the fragment, the user and the password,
// and without the pieces of the path that can be a secret (fullPaths keeps the path whole). Another scheme keeps only
// its name; what cannot be read, nothing.
func cleanAddress(raw string, fullPaths bool) string {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme == "" {
		return ""
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return u.Scheme + ":"
	}
	if u.Host == "" {
		return ""
	}
	// resolves . and .., as the server that receives it does
	u = u.ResolveReference(&url.URL{Path: u.Path, RawPath: u.RawPath})
	origin := u.Scheme + "://" + addressHost(u)
	path := u.EscapedPath()
	if path == "" {
		path = "/"
	}
	if fullPaths || path == "/" {
		return origin + path
	}
	if isSecretHost(strings.ToLower(u.Hostname())) {
		return origin + "/" + Redacted
	}
	return origin + cleanPath(path)
}

// cleanPath hides the pieces of a path that can be a secret.
func cleanPath(path string) string {
	segments := strings.Split(path, "/")
	for i, s := range segments {
		if isSecretSegment(s) {
			segments[i] = Redacted
		}
	}
	return strings.Join(segments, "/")
}

// cleanSpanAddress is the address of an outgoing call's span: the same path as the step's, with the query kept (the
// redaction hides its parameters by name).
func cleanSpanAddress(raw string, fullPaths bool) string {
	clean := cleanAddress(raw, fullPaths)
	if u, err := url.Parse(raw); err == nil && u.RawQuery != "" && u.Host != "" && clean != "" {
		clean += "?" + u.RawQuery
	}
	return clean
}

// addressHost is the host in lower case, without the port the scheme already says.
func addressHost(u *url.URL) string {
	host := strings.ToLower(u.Host)
	if port := u.Port(); (u.Scheme == "http" && port == "80") || (u.Scheme == "https" && port == "443") {
		host = strings.TrimSuffix(host, ":"+port)
	}
	return host
}
