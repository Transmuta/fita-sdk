package fita

// The redaction of a text. The credential in the middle of it is in internal/secrets, and what a driver writes, in
// driver_text.go.
//
// The searches walk the text only forward: the cost is linear, with no regular expression (Go's is linear too, but 100
// times slower). The text comes from outside, and a slow search would stop the app of whoever uses the SDK with a single
// request.

import (
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
	"fita.sh/go/internal/secrets"
)

// maxString is the maximum size of a text, in characters.
const maxString = 32 * 1024

// hidable are the bytes one of which is in every text with something to hide: a space after Bearer (Unicode's too), the
// period of a JWT, what separates a name from its value, a digit of a document, and what hideDriverText looks for.
var hidable = func() (set [256]bool) {
	for c := range set {
		set[c] = c <= ' ' || c >= utf8.RuneSelf || isDigit(byte(c)) || signs[c] != 0 || c == '.' || c == '='
	}
	return set
}()

// text hides what a driver wrote (driver_text.go) and the credential (the Bearer token, the field of an object written
// in the text, the JWT and the parameter with a secret's name), always, and card, CPF and CNPJ when patterns is on. The
// cost is linear on the size of the text, which comes from outside.
func (p *policy) text(value string) string { return p.textOf(value, known{}) }

// textOf is the same for a text the rest of its item says something of.
func (p *policy) textOf(value string, k known) string {
	i := 0
	for i < len(value) && !hidable[value[i]] {
		i++
	}
	if i == len(value) && i <= maxString {
		return value // most are names and single words
	}
	out := value
	if cut := truncate(out, maxString); len(cut) < len(out) {
		out = cut + "…"
	}
	out = p.around(out, func(s string) string { return hideDriverText(s, k) })
	// again: what went from the middle of a text may leave a token by itself. In "authorization:Bearer abc", the object and
	// the parameter only hide up to the space, and the token would stay; and a CPF replaced inside a JWT would hide it from
	// the search
	out = p.hideSecrets(secrets.HideTokens(secrets.HideBearer(out, secrets.BlankAt)))
	// after a line break, only at the end: "Bearer\npassword: abc" is a name with its value, and not a token
	return secrets.HideBearer(out, secrets.StartAt)
}

// around is what read leaves of a text, without the secrets that have a number read would take out of the middle.
func (p *policy) around(text string, read func(string) string) string {
	return secrets.Around(text, p, read, p.hideSecrets, Redacted)
}

// hideSecrets hides the fields and the parameters with a secret's name, and the documents.
func (p *policy) hideSecrets(s string) string {
	hasField, hasParam := secrets.HasField(s), strings.IndexByte(s, '=') >= 0
	if hasField {
		s = secrets.HideFields(s, p, nil)
	}
	if p.patterns && strings.ContainsAny(s, "0123456789") {
		s = redactDocuments(s)
	}
	if hasParam {
		s = secrets.HideParams(s, p, nil)
	}
	if hasField {
		s = secrets.HideWords(s, p)
	}
	return s
}

// spaceAt returns the size of the space that starts at i, or 0.
func spaceAt(s string, i int) int {
	if i < len(s) && s[i] > ' ' && s[i] < utf8.RuneSelf {
		return 0
	}
	r, size := utf8.DecodeRuneInString(s[i:])
	if size == 0 || !querytext.IsSpace(r) {
		return 0
	}
	return size
}

// runOf returns where the run of bytes that starts at i ends.
func runOf(s string, i int, in func(byte) bool) int { return secrets.Run(s, i, in) }

// rest finishes a text built in pieces; if nothing changed, it is the original one.
func rest(b *strings.Builder, s string, last int) string { return secrets.Rest(b, s, last) }

func isLower(c byte) bool { return c >= 'a' && c <= 'z' }
