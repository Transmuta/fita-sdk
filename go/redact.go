package fita

// What does not leave the app (https://fita.sh/docs/sdk, "What does not leave the app").
//
// Every log, error, event and span goes through here before entering the queue. There are two layers:
//
//   - always hidden, with no option that turns it off: password, secret, token, API key, private key,
//     credential, authorization, cookie and CSRF, by the field name, and in the text the token after a
//     Bearer, a JWT, the value of a parameter with a secret's name (?token=…) and that of the field of an
//     object the app wrote into the text (a %+v, a JSON);
//   - hidden by default, you choose: CPF, CNPJ, card and CVV, by the field name and by the format in
//     every text (a card that passes Luhn, CPF and CNPJ with the right check digits). Allow lets an exact
//     name through, and DisablePatterns turns off the search by format.
//
// The name is compared without case and without - and _ (accessToken, X-Api-Key, user_password). And the
// size has a cap: text up to 32,768 characters, 10 levels, 200 fields per object (in a log, not counting the ones the
// SDK itself puts) and 100 items per list. The rules are the ones in contract/redact.json.
//
// This file has the options and the field name rule. The whole value is walked in redact_value.go, and the
// text is redacted in redact_text.go (the credential), redact_objects.go (the object written into the text) and
// redact_documents.go (CPF, CNPJ and card).

import (
	"regexp"
	"strings"
)

// Redacted is what stays in place of what cannot go out.
const Redacted = "[redacted]"

// The names that never go out: no option removes any of them. The Portuguese ones are field names of Brazilian apps.
var alwaysSecret = []string{
	"senha", "password", "passwd", "secret", "token", "apikey", "privatekey",
	"credential", "authorization", "cookie", "csrf", "xsrf",
}

// The names hidden by default, which you can release with Allow.
var secretByDefault = []string{"cartao", "card", "cvv", "cpf", "cnpj"}

// RedactOptions adjusts the redaction. A credential (password, token, key, authorization, cookie) always goes
// out as [redacted], and nothing here changes that.
type RedactOptions struct {
	// Fields are extra field names to hide: the name contains the text, regardless of case, hyphens and
	// underscores.
	Fields []string
	// FieldPatterns hide the fields whose name matches the expression.
	FieldPatterns []*regexp.Regexp
	// Allow releases an exact name from what is hidden by default (CPF, CNPJ, card). A credential cannot be
	// released: the SDK warns and keeps hiding it.
	Allow []string
	// DisablePatterns turns off the search for CPF, CNPJ and card inside the text. A secret parameter in an
	// address (?token=…) is still hidden.
	DisablePatterns bool
}

// policy is the options once read, with the names in the form they are compared in.
type policy struct {
	added    []string
	regexps  []*regexp.Regexp
	allowed  map[string]bool
	patterns bool     // the search for documents in the text is on
	refused  []string // what the app tried to release and cannot
}

// normalizeName removes the case and whatever is not a letter or a digit: X-Api-Key becomes xapikey.
func normalizeName(name string) string {
	lower := strings.ToLower(name)
	var b strings.Builder
	b.Grow(len(lower))
	for i := 0; i < len(lower); i++ {
		c := lower[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			b.WriteByte(c)
		}
	}
	return b.String()
}

func containsAny(normalized string, list []string) bool {
	for _, item := range list {
		if strings.Contains(normalized, item) {
			return true
		}
	}
	return false
}

// makePolicy reads the app's options.
func makePolicy(o RedactOptions) *policy {
	p := &policy{allowed: map[string]bool{}, patterns: !o.DisablePatterns, refused: []string{}}
	for _, f := range o.Fields {
		if n := normalizeName(f); n != "" {
			p.added = append(p.added, n)
		}
	}
	for _, r := range o.FieldPatterns {
		if r != nil {
			p.regexps = append(p.regexps, r)
		}
	}
	for _, name := range o.Allow {
		n := normalizeName(name)
		if n == "" {
			continue
		}
		if containsAny(n, alwaysSecret) {
			p.refused = append(p.refused, name)
		} else {
			p.allowed[n] = true
		}
	}
	return p
}

// isSecretName says whether the value of the field with this name is hidden.
func (p *policy) isSecretName(name string) bool {
	n := normalizeName(name)
	if containsAny(n, alwaysSecret) {
		return true
	}
	if p.allowed[n] {
		return false
	}
	if containsAny(n, secretByDefault) || containsAny(n, p.added) {
		return true
	}
	for _, r := range p.regexps {
		if r.MatchString(name) {
			return true
		}
	}
	return false
}

// The ids the SDK itself puts (the trace's and the error event's) go through intact, if they have the exact
// shape of an id: 32 or 16 lowercase hexadecimal digits. In any other shape (whatever the app or BeforeSend
// puts there), the redaction applies as always.
type idPath struct {
	path []string
	size int
}

var sdkIDs = map[string][]idPath{
	"log": {{[]string{"trace_id"}, 32}, {[]string{"span_id"}, 16}},
	"error": {
		{[]string{"event_id"}, 32},
		{[]string{"contexts", "trace", "trace_id"}, 32},
		{[]string{"contexts", "trace", "span_id"}, 16},
	},
}

// isID says whether s has the exact shape of one of the SDK's ids.
func isID(s string, size int) bool {
	if len(s) != size {
		return false
	}
	return runOf(s, 0, func(c byte) bool { return isDigit(c) || (c >= 'a' && c <= 'f') }) == size
}

// isLogField says whether the name is of a field the SDK itself puts in a log. They stay out of the field cap, which is
// for the app's fields: counted together, a log with 200 fields lost its own message.
func isLogField(name string) bool {
	switch name {
	case "dt", "level", "message", "service", "env", "release", "user_id", "trace_id", "span_id", "logger":
		return true
	}
	return strings.HasPrefix(name, "flag.")
}

// digMap walks down the maps, one name at a time.
func digMap(value any, path []string) any {
	for _, key := range path {
		m, ok := value.(map[string]any)
		if !ok {
			return nil
		}
		value = m[key]
	}
	return value
}

// redactItem redacts the data of an item (kind: "log", "error", "event"...) and leaves the SDK's ids
// intact.
func redactItem(kind string, data any, p *policy) any {
	w := newWalker(p)
	if kind == "log" {
		w.uncounted = isLogField
	}
	clean := w.clean(data)
	for _, id := range sdkIDs[kind] {
		value, ok := digMap(data, id.path).(string)
		if !ok || !isID(value, id.size) {
			continue
		}
		parent, ok := digMap(clean, id.path[:len(id.path)-1]).(map[string]any)
		last := id.path[len(id.path)-1]
		if _, has := parent[last]; ok && has {
			parent[last] = value
		}
	}
	return clean
}
