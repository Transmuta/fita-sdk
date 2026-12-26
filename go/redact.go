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
// text is redacted in redact_text.go (the credential), redact_objects.go (the object written into the text) and
// redact_documents.go (CPF, CNPJ and card).

import (
	"regexp"
	"strings"
	"sync"
)

// Redacted is what stays in place of what cannot go out.
const Redacted = "[redacted]"

// The names of a credential, anywhere in the field name. The Portuguese ones are field names of Brazilian apps.
var credentialNames = []string{
	"senha", "password", "passwd", "secret", "token", "apikey", "privatekey",
	"credential", "authorization", "cookie", "csrf", "xsrf",
}

// The names of personal data, each a whole word of the field name.
var personalNames = map[string]bool{
	"cartao": true, "cartoes": true, "card": true, "cards": true, "cvv": true, "cvvs": true,
	"cpf": true, "cpfs": true, "cnpj": true, "cnpjs": true, "creditcard": true, "creditcards": true,
	"debitcard": true, "debitcards": true, "cardnumber": true, "cardnumbers": true,
}

// what every name above has, to leave the other names without splitting them into words
var personalHints = []string{"cart", "card", "cvv", "cpf", "cnpj"}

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
	kind valueKind
}

// maxKnownNames is the cap on the names kept, and maxKnownName, on the size of each: an app can also use an id as a name.
const (
	maxKnownNames = 2000
	maxKnownName  = 64
)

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
	p := &policy{allowed: map[string]bool{}, patterns: !o.DisablePatterns, released: []string{}}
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
		p.allowed[n] = true
		if isCredential(n) {
			p.released = append(p.released, name)
		}
	}
	return p
}

// valueKind is what tells a value that cannot be a secret from the others.
type valueKind int

const (
	otherValue valueKind = iota
	boolValue
	numberValue
)

func isCredential(normalized string) bool { return containsAny(normalized, credentialNames) }

// chosen is what the app decided about the name: let it through, or hide it whatever the value. ok is false when it
// decided nothing.
func (p *policy) chosen(name, normalized string) (hide, ok bool) {
	if p.allowed[normalized] {
		return false, true
	}
	if containsAny(normalized, p.added) {
		return true, true
	}
	for _, r := range p.regexps {
		if r.MatchString(name) {
			return true, true
		}
	}
	return false, false
}

// isSecretName says whether the value of the field with this name is hidden.
func (p *policy) isSecretName(name string, kind valueKind) bool {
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

func (p *policy) decide(name string, kind valueKind) bool {
	n := normalizeName(name)
	if hide, ok := p.chosen(name, n); ok {
		return hide
	}
	return (isCredential(n) || isPersonal(name, n)) && !harmless(name, kind, isCredential)
}

// isSecretParam is the same for a parameter in a text (?code=…), whose list of names is longer. value is what the text
// has after the =.
func (p *policy) isSecretParam(name, value string) bool {
	if hide, ok := p.chosen(name, normalizeName(name)); ok {
		return hide
	}
	return !harmless(name, bareKind(value), isSecretParam)
}

// isPersonal says whether one of the words of the name is personal data's.
func isPersonal(name, normalized string) bool {
	if !containsAny(normalized, personalHints) {
		return false
	}
	for _, w := range nameWords(name) {
		if personalNames[w] {
			return true
		}
	}
	return false
}

// harmless says whether the value cannot be a secret: true, false, and a count, which is a number under tokens, in the
// plural, with nothing else of a credential in the name. Any other number may be one (reset_token: 482913).
func harmless(name string, kind valueKind, isSecret func(string) bool) bool {
	if kind != numberValue {
		return kind == boolValue
	}
	counts := false
	var others strings.Builder
	for _, w := range nameWords(name) {
		if w == "tokens" {
			counts = true
		} else {
			others.WriteString(w)
		}
	}
	return counts && !isSecret(others.String())
}

// nameWords are the words of a name, in lower case: cardNumber, CPFCliente and user.card_2 have card, cpf and card.
func nameWords(name string) []string {
	var words []string
	start := 0
	cut := func(end int) {
		if end > start {
			words = append(words, strings.ToLower(name[start:end]))
		}
		start = end
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		switch {
		case !isLower(c) && !isUpper(c):
			cut(i)
			start = i + 1
		case i > start && isUpper(c) && (isLower(name[i-1]) || (i+1 < len(name) && isLower(name[i+1]))):
			cut(i)
		}
	}
	cut(len(name))
	return words
}

func isLower(c byte) bool { return c >= 'a' && c <= 'z' }
func isUpper(c byte) bool { return c >= 'A' && c <= 'Z' }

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
