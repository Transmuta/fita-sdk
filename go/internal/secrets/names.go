// Package secrets finds the credentials in a text, for the main package's redaction and for the query of a span: the token
// after a Bearer, a JWT, the field of an object written in the text and the parameter with a secret's name.
//
// The text comes from outside: every search walks it only forward, with no regular expression, and the cost is linear.
package secrets

import "strings"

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

// The pieces that make an address parameter's name a secret (sig also matches signature).
var secretParams = []string{"token", "key", "senha", "secret", "password", "passwd", "code", "sig", "auth"}

// Names decides which names have a secret under them.
type Names interface {
	// IsSecretName says whether the value of the field with this name is hidden.
	IsSecretName(name string, kind Kind) bool
	// IsSecretParam is the same for a parameter in a text (?code=…), whose list of names is longer. value is what the text
	// has after the =.
	IsSecretParam(name, value string) bool
}

// Known are the names the SDK knows, without the app's own.
type Known struct{}

// IsSecretName says whether the name is a credential's or personal data's.
func (Known) IsSecretName(name string, kind Kind) bool {
	n := Normalize(name)
	return (IsCredential(n) || isPersonal(name, n)) && !harmless(name, kind, IsCredential)
}

// IsSecretParam says whether the name is a secret's in an address.
func (Known) IsSecretParam(name, value string) bool {
	// how long Ecto took to read the rows, whose name has code in it
	if Normalize(name) == "decode" && isTime(value) {
		return false
	}
	return !harmless(name, bareKind(value), isSecretParam)
}

// isTime says whether the value is only how long something took: 0.5ms, 12.3µs.
func isTime(value string) bool {
	end := Run(value, 0, isDigit)
	if end > 0 && end+1 < len(value) && value[end] == '.' {
		end = Run(value, end+1, isDigit)
	}
	switch value[end:] {
	case "ms", "us", "µs", "μs", "ns", "s":
		return end > 0
	}
	return false
}

func isSecretParam(name string) bool { return ContainsAny(strings.ToLower(name), secretParams) }

// Normalize removes the case and whatever is not a letter or a digit: X-Api-Key becomes xapikey.
func Normalize(name string) string {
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

func ContainsAny(normalized string, list []string) bool {
	for _, item := range list {
		if strings.Contains(normalized, item) {
			return true
		}
	}
	return false
}

// Kind is what tells a value that cannot be a secret from the others.
type Kind int

const (
	Other Kind = iota
	Bool
	Number
)

func IsCredential(normalized string) bool { return ContainsAny(normalized, credentialNames) }

// isPersonal says whether one of the words of the name is personal data's.
func isPersonal(name, normalized string) bool {
	if !ContainsAny(normalized, personalHints) {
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
func harmless(name string, kind Kind, isSecret func(string) bool) bool {
	if kind != Number {
		return kind == Bool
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

func isDigit(c byte) bool { return c >= '0' && c <= '9' }
func isAlnum(c byte) bool { return isDigit(c) || (c|0x20 >= 'a' && c|0x20 <= 'z') }

// bareKind is what a value written with no quotes is: true and false (True, in Python), a number, or neither. What
// comes after it in a sentence or closes the object (500, or 500}) is not part of it.
func bareKind(value string) Kind {
	value = strings.TrimRight(value, ",;)}]")
	if strings.EqualFold(value, "true") || strings.EqualFold(value, "false") {
		return Bool
	}
	value = strings.TrimPrefix(value, "-")
	whole := Run(value, 0, isDigit)
	if whole == 0 {
		return Other
	}
	if whole < len(value) && value[whole] == '.' {
		if end := Run(value, whole+1, isDigit); end > whole+1 {
			whole = end
		}
	}
	if whole == len(value) {
		return Number
	}
	return Other
}
