package fita

// What does not leave the app (https://fita.sh/docs/sdk, "What does not leave the app").
//
// Every log, error, event and span goes through here before entering the queue. There are two layers:
//
//   - the credential: password, secret, token, API key, private key, credential, authorization, cookie and CSRF,
//     by the field name, and in the text the token after a Bearer, a JWT, the value of a parameter with a
//     secret's name (?token=…) and that of the field of an object the app wrote into the text (a %+v, a JSON);
//   - the personal data: CPF, CNPJ, card and CVV, by the field name (as a whole word: discard is not a card) and
//     by the format in every text (a card that passes Luhn, CPF and CNPJ with the right check digits).
//     DisablePatterns turns off the search by format.
//
// What cannot be a secret stays: true, false and a count of tokens (prompt_tokens: 812). Allow lets an exact name
// through, whatever it is; a Bearer token and a JWT are hidden even there.
//
// The name is compared without case and without - and _ (accessToken, X-Api-Key, user_password). And the
// size has a cap: text up to 32,768 characters, 10 levels, 200 fields per object (in a log, not counting the ones the
// SDK itself puts) and 100 items per list. The rules are the ones in contract/redact.json.
//
// This file has the options and the field name rule. The whole value is walked in redact_value.go, and the
// text is redacted in redact_text.go and redact_documents.go (CPF, CNPJ and card). The names, and the credential in the
// middle of a text, are in internal/secrets, because the query of a span needs them too.

import (
	"regexp"
	"strings"
	"sync"

	"fita.sh/go/internal/secrets"
)

// Redacted is what stays in place of what cannot go out.
const Redacted = "[redacted]"

// RedactOptions adjusts the redaction. A Bearer token and a JWT always go out as [redacted], and nothing here
// changes that.
type RedactOptions struct {
	// Fields are extra field names to hide: the name contains the text, regardless of case, hyphens and
	// underscores.
	Fields []string
	// FieldPatterns hide the fields whose name matches the expression.
	FieldPatterns []*regexp.Regexp
	// Allow releases an exact name: token_count, cpf. With a credential's name, the value goes to Fita in the
	// clear, and the SDK says so once.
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
	released []string // the names of a credential the app chose to send
	known    knownNames
}

// knownNames are the names already decided: an app logs the same ones all day, and reading a name costs more than the
// rest of the redaction of a short value.
type knownNames struct {
	mu   sync.RWMutex
	hide map[nameAndKind]bool
}

type nameAndKind struct {
	name string
	kind secrets.Kind
}

// maxKnownNames is the cap on the names kept, and maxKnownName, on the size of each: an app can also use an id as a name.
const (
	maxKnownNames = 2000
	maxKnownName  = 64
)

// makePolicy reads the app's options.
func makePolicy(o RedactOptions) *policy {
	p := &policy{allowed: map[string]bool{}, patterns: !o.DisablePatterns, released: []string{}}
	for _, f := range o.Fields {
		if n := secrets.Normalize(f); n != "" {
			p.added = append(p.added, n)
		}
	}
	for _, r := range o.FieldPatterns {
		if r != nil {
			p.regexps = append(p.regexps, r)
		}
	}
	for _, name := range o.Allow {
		n := secrets.Normalize(name)
		if n == "" {
			continue
		}
		p.allowed[n] = true
		if secrets.IsCredential(n) {
			p.released = append(p.released, name)
		}
	}
	return p
}

// chosen is what the app decided about the name: let it through, or hide it whatever the value. ok is false when it
// decided nothing.
func (p *policy) chosen(name, normalized string) (hide, ok bool) {
	if p.allowed[normalized] {
		return false, true
	}
	if secrets.ContainsAny(normalized, p.added) {
		return true, true
	}
	for _, r := range p.regexps {
		if r.MatchString(name) {
			return true, true
		}
	}
	return false, false
}

// IsSecretName says whether the value of the field with this name is hidden.
func (p *policy) IsSecretName(name string, kind secrets.Kind) bool {
	if len(name) > maxKnownName {
		return p.decide(name, kind)
	}
	key := nameAndKind{name, kind}
	p.known.mu.RLock()
	hide, ok := p.known.hide[key]
	p.known.mu.RUnlock()
	if ok {
		return hide
	}
	hide = p.decide(name, kind)
	p.known.mu.Lock()
	defer p.known.mu.Unlock()
	if p.known.hide == nil || len(p.known.hide) >= maxKnownNames {
		p.known.hide = map[nameAndKind]bool{}
	}
	key.name = strings.Clone(name) // it may be a piece of a big text
	p.known.hide[key] = hide
	return hide
}

func (p *policy) decide(name string, kind secrets.Kind) bool {
	n := secrets.Normalize(name)
	if hide, ok := p.chosen(name, n); ok {
		return hide
	}
	return secrets.Known{}.IsSecretName(name, kind)
}

// IsSecretParam is the same for a parameter in a text (?code=…), whose list of names is longer. value is what the text
// has after the =.
func (p *policy) IsSecretParam(name, value string) bool {
	n := secrets.Normalize(name)
	if hide, ok := p.chosen(name, n); ok {
		return hide
	}
	return secrets.Known{}.IsSecretParam(name, value)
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
	fields, _ := data.(map[string]any)
	w.known.mysql = isMySQLItem(fields)
	if kind == "log" {
		w.uncounted = isLogField
		w.known.query = isQueryLogger(loggerName("", fields))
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
