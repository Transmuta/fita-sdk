package fita

// Which addresses the traceparent goes to in the app's outgoing calls (contract/targets.json). None by default: the
// trace's id does not leak to another company's service. The call becomes a span all the same.

import (
	"net/url"
	"regexp"
	"slices"
	"strings"
)

// target is one of them: a text in lower case (a host, *.domain, the beginning of a URL or *), or an expression over
// the whole URL.
type target struct {
	text    string
	pattern *regexp.Regexp
}

// readTargets puts together the texts and the expressions. The environment variable, separated by commas, wins over
// both.
func readTargets(variable string, texts []string, patterns []*regexp.Regexp, warn warnFunc) []target {
	if variable != "" {
		texts, patterns = strings.Split(variable, ","), nil
	}
	var out []target
	for _, t := range texts {
		if t = strings.ToLower(strings.TrimSpace(t)); t != "" {
			out = append(out, target{text: t})
		}
	}
	for _, p := range patterns {
		if p == nil {
			warn("init:targets", "TracePropagationPatterns has a nil expression, which was left out.")
			continue
		}
		out = append(out, target{pattern: p})
	}
	return out
}

func (t target) matches(raw string, u *url.URL) bool {
	switch {
	case t.pattern != nil:
		return t.pattern.MatchString(raw)
	case t.text == "*":
		return true
	case strings.Contains(t.text, "://"):
		after, ok := strings.CutPrefix(strings.ToLower(raw), t.text)
		return ok && (after == "" || strings.HasSuffix(t.text, "/") || strings.IndexByte("/?#", after[0]) >= 0)
	}
	host := strings.ToLower(u.Hostname())
	if strings.HasPrefix(t.text, "*.") {
		return strings.HasSuffix(host, t.text[1:])
	}
	return t.text == host || t.text == addressHost(u) || t.text == strings.ToLower(u.Host)
}

// isTarget says whether the traceparent goes to this address.
func isTarget(raw string, targets []target) bool {
	if len(targets) == 0 {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme == "" || u.Host == "" {
		return false
	}
	return slices.ContainsFunc(targets, func(t target) bool { return t.matches(raw, u) })
}
