package fita

// The errors the app chose not to send (contract/ignore_errors.json), as in Sentry: by their type or message.

import (
	"regexp"
	"slices"
	"strings"
)

// ignoreRules are the texts and the expressions of the options.
type ignoreRules struct {
	texts    []string
	patterns []*regexp.Regexp
}

func readIgnoreErrors(texts []string, patterns []*regexp.Regexp, warn warnFunc) ignoreRules {
	var out ignoreRules
	for _, t := range texts {
		if t != "" { // it would ignore every error
			out.texts = append(out.texts, t)
		}
	}
	for _, p := range patterns {
		if p == nil {
			warn("init:ignore", "IgnoreErrorPatterns has a nil expression, which was left out.")
			continue
		}
		out.patterns = append(out.patterns, p)
	}
	return out
}

// matches says whether an error of this type and message is one of them: the text appears, or the expression finds
// itself, in the message or in "Type: message".
func (r ignoreRules) matches(typeName, message string) bool {
	full := typeName + ": " + message
	return slices.ContainsFunc(r.texts, func(t string) bool { return strings.Contains(message, t) || strings.Contains(full, t) }) ||
		slices.ContainsFunc(r.patterns, func(p *regexp.Regexp) bool { return p.MatchString(message) || p.MatchString(full) })
}
