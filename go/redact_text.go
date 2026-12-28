package fita

// The redaction of a text, and the credential in the middle of it: the token after a Bearer, a JWT and the value of a
// parameter with a secret's name. The field of an object written in the text is in redact_objects.go.
//
// The three searches walk the text only once, forward: the cost is linear, with no regular expression (Go's is
// linear too, but 100 times slower). The text comes from outside, and a slow search would stop the app of whoever
// uses the SDK with a single request.

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
)

// maxString is the maximum size of a text, in characters.
const maxString = 32 * 1024

// The pieces that make an address parameter's name a secret (sig also matches signature).
var secretParams = []string{"token", "key", "senha", "secret", "password", "passwd", "code", "sig", "auth"}

// isSpace is a space as Python or JS understands it (\s), and not only ASCII's. It says where a secret may start: what
// ends one is spaceAt's.
func isSpace(r rune) bool {
	return unicode.IsSpace(r) || (r >= 0x1c && r <= 0x1f) || r == 0xfeff
}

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
func (p *policy) text(value string) string {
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
	out = hideDriverText(out)
	// the Bearer and the JWT go first: in "authorization:Bearer abc", the object and the parameter only hide up to
	// the space, and the token would stay; and a CPF replaced inside a JWT would hide it from the search
	out = redactBearer(out, func(s string, i int) int { return runOf(s, i, isBlank) - i })
	if strings.Contains(out, "eyJ") {
		out = redactJWT(out)
	}
	params := strings.IndexByte(out, '=') >= 0
	if params || strings.IndexByte(out, ':') >= 0 {
		out = p.redactObjects(out)
	}
	if p.patterns && strings.ContainsAny(out, "0123456789") {
		out = redactDocuments(out)
	}
	if params {
		out = p.redactParams(out)
	}
	// after any other space, only at the end: "Bearer\npassword: abc" is a name with its value, and not a token
	return redactBearer(out, startAt)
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

// startAt is the size of the space that starts at i and may come before a secret, or 0: isSpace's.
func startAt(s string, i int) int {
	if i < len(s) && s[i] > ' ' && s[i] < utf8.RuneSelf {
		return 0
	}
	r, size := utf8.DecodeRuneInString(s[i:])
	if size == 0 || !isSpace(r) {
		return 0
	}
	return size
}

// isNameByte are the characters of a parameter name, and those of a JWT: letter, digit, hyphen and underscore.
func isNameByte(c byte) bool { return isAlnum(c) || c == '-' || c == '_' }

// isTokenByte are the characters of a Bearer token (RFC 6750).
func isTokenByte(c byte) bool {
	return isNameByte(c) || c == '.' || c == '~' || c == '+' || c == '/' || c == '='
}

// runOf returns where the run of bytes that starts at i ends.
func runOf(s string, i int, in func(byte) bool) int {
	for i < len(s) && in(s[i]) {
		i++
	}
	return i
}

func isBlank(c byte) bool { return c == ' ' || c == '\t' }

// redactBearer hides the token after a "Bearer ", in any case and with no letter or digit before it. What is only
// letters, shorter than 20 and maybe with a period at the end, is a word ("Bearer authentication failed"), and
// stays. gap is the size of a space between the two that starts at i, or 0.
func redactBearer(s string, gap func(s string, i int) int) string {
	const word = "bearer"
	var b strings.Builder
	last := 0
	for i := 0; i+len(word) < len(s); i++ {
		if s[i]|0x20 != 'b' || !strings.EqualFold(s[i:i+len(word)], word) || (i > 0 && isAlnum(s[i-1])) {
			continue
		}
		start := i + len(word)
		for size := gap(s, start); size > 0; size = gap(s, start) {
			start += size
		}
		end := runOf(s, start, isTokenByte)
		if start > i+len(word) && end-start >= 8 && !isWord(s[start:end]) {
			b.WriteString(s[last:start])
			b.WriteString(Redacted)
			last = end
			i = end - 1
			continue
		}
		i = start - 1
	}
	return rest(&b, s, last)
}

// isWord says whether what comes after the Bearer is a word, and not a token.
func isWord(token string) bool {
	token = strings.TrimSuffix(token, ".")
	for i := 0; i < len(token); i++ {
		if c := token[i] | 0x20; c < 'a' || c > 'z' {
			return false
		}
	}
	return len(token) < 20
}

// redactJWT hides a loose JWT, eyJ….eyJ….…, with an empty signature or not.
func redactJWT(s string) string {
	const head = "eyJ"
	var b strings.Builder
	last, at := 0, 0
	for {
		i := strings.Index(s[at:], head)
		if i < 0 {
			return rest(&b, s, last)
		}
		i += at
		header := runOf(s, i, isNameByte)
		at = header
		if (i > 0 && isNameByte(s[i-1])) || !strings.HasPrefix(s[header:], "."+head) {
			continue
		}
		payload := runOf(s, header+1, isNameByte)
		if payload >= len(s) || s[payload] != '.' {
			continue
		}
		b.WriteString(s[last:i])
		b.WriteString(Redacted)
		last = runOf(s, payload+1, isNameByte)
		at = last
	}
}

// redactParams hides the value of a parameter with a secret's name: at the start of the text or after ?, &, ; or
// a space, up to the &, the #, the quote or the space. The start matters: OpenTelemetry records the query without
// the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
func (p *policy) redactParams(s string) string {
	var b strings.Builder
	last, at := 0, 0
	for {
		end := runOf(s, at, isNameByte)
		if end < len(s) && s[end] == '=' && isSecretParam(s[at:end]) && !alreadyHidden(s, end+1) {
			if stop := paramEnd(s, end+1); p.isSecretParam(s[at:end], s[end+1:stop]) {
				b.WriteString(s[last : end+1])
				b.WriteString(Redacted)
				last, end = stop, stop
			}
		}
		for at = -1; end < len(s); end++ {
			if size := startAt(s, end); size > 0 {
				at = end + size
				break
			}
			if c := s[end]; c == '?' || c == '&' || c == ';' {
				at = end + 1
				break
			}
		}
		if at < 0 {
			return rest(&b, s, last)
		}
	}
}

// paramEnd is where the value of a parameter that starts at i ends.
func paramEnd(s string, i int) int {
	for i < len(s) && !strings.ContainsRune("&#\"'", rune(s[i])) && spaceAt(s, i) == 0 {
		i++
	}
	return i
}

// bareKind is what a value written with no quotes is: true and false (True, in Python), a number, or neither. What
// comes after it in a sentence or closes the object (500, or 500}) is not part of it.
func bareKind(value string) valueKind {
	value = strings.TrimRight(value, ",;)}]")
	if strings.EqualFold(value, "true") || strings.EqualFold(value, "false") {
		return boolValue
	}
	value = strings.TrimPrefix(value, "-")
	whole := runOf(value, 0, isDigit)
	if whole == 0 {
		return otherValue
	}
	if whole < len(value) && value[whole] == '.' {
		if end := runOf(value, whole+1, isDigit); end > whole+1 {
			whole = end
		}
	}
	if whole == len(value) {
		return numberValue
	}
	return otherValue
}

// alreadyHidden says whether the value that starts at i was already redacted as the field of an object: it is between
// quotes, or is a whole [redacted]. Without this, {id=7, senha=x, nome=Ana} would lose the comma.
func alreadyHidden(s string, i int) bool {
	if quoteAt(s, i) != "" {
		return true
	}
	after, ok := strings.CutPrefix(s[i:], Redacted)
	return ok && (after == "" || strings.IndexByte(`,}])"'&#`, after[0]) >= 0 || spaceAt(after, 0) > 0)
}

func isSecretParam(name string) bool { return containsAny(strings.ToLower(name), secretParams) }

// rest finishes a text built in pieces; if nothing changed, it is the original one.
func rest(b *strings.Builder, s string, last int) string {
	if last == 0 {
		return s
	}
	b.WriteString(s[last:])
	return b.String()
}
