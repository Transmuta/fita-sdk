package secrets

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// The tokens in the middle of a text: what comes after a Bearer, and a JWT. They go before anything else reads the text.
// What hides the values of a statement takes a number out of the middle of a token (Bearer 8S-4932-joRp…), and what is
// left no longer looks like one: it would go out.

// HideTokens is the text without its tokens.
func HideTokens(s string) string {
	s = hideBearer(s, BlankAt, false)
	if strings.Contains(s, "eyJ") {
		s = hideJWT(s)
	}
	return s
}

// IsBlank is a space inside a line: the ones of the keyboard, and the ones a text gets from a page, a document or a phone
// (contract/redact.json, spaces).
func IsBlank(r rune) bool {
	switch r {
	case '\n', '\r':
		return false
	case '\ufeff':
		return true
	}
	return unicode.IsSpace(r)
}

// BlankAt is the size of the space inside a line that starts at i, or 0.
func BlankAt(s string, i int) int { return SizeOf(s, i, IsBlank) }

// SizeOf is the size of the space of that kind that starts at i, or 0.
func SizeOf(s string, i int, in func(rune) bool) int {
	if i < len(s) && s[i] > ' ' && s[i] < utf8.RuneSelf {
		return 0
	}
	r, size := utf8.DecodeRuneInString(s[i:])
	if size == 0 || !in(r) {
		return 0
	}
	return size
}

// EndsValue says whether the byte ends a value with no quotes. An unusual space is part of it: nobody knows which side
// of it the secret is on.
func EndsValue(c byte) bool { return c == ' ' || c == '\t' || c == '\n' || c == '\r' }

// ParamEnd is where the value of a parameter that starts at i ends.
func ParamEnd(s string, i int) int {
	for i < len(s) && strings.IndexByte("&#\"'", s[i]) < 0 && !EndsValue(s[i]) {
		i++
	}
	return i
}

// isTokenByte are the characters of a Bearer token (RFC 6750).
func isTokenByte(c byte) bool {
	return IsNameByte(c) || c == '.' || c == '~' || c == '+' || c == '/' || c == '='
}

// HideBearer hides the token after a "Bearer ", in any case and with no letter or digit before it. What is only
// letters, shorter than 20 and maybe with a period at the end, is a word ("Bearer authentication failed"), and
// stays. gap is the size of a space between the two that starts at i, or 0.
//
// With an unusual space after the token, all of it goes up to a plain space, and that is for after everything else: it
// may be the first word of a statement.
func HideBearer(s string, gap func(s string, i int) int) string { return hideBearer(s, gap, true) }

func hideBearer(s string, gap func(s string, i int) int, isLast bool) string {
	const word = "bearer"
	var b strings.Builder
	last := 0
	for i := 0; i+len(word) < len(s); i++ {
		if s[i]|0x20 != 'b' || !strings.EqualFold(s[i:i+len(word)], word) || (i > 0 && isAlnum(s[i-1]) && !endsInColor(s, i)) {
			continue
		}
		blank := colorEnd(s, i+len(word))
		start := blank
		for size := gap(s, start); size > 0; size = gap(s, start) {
			start += size
		}
		hasBlank := start > blank
		if hasBlank {
			start = colorEnd(s, start)
		}
		end := Run(s, start, isTokenByte)
		isToken := end-start >= 8 && !isWord(s[start:end])
		if isLast && strings.HasPrefix(s[start:], Redacted) {
			end, isToken = start+len(Redacted), true
		}
		if hasBlank && isToken {
			if isLast && BlankAt(s, end) > 0 {
				end = ParamEnd(s, end)
			}
			b.WriteString(s[last:start])
			b.WriteString(Redacted)
			last = end
			i = end - 1
			continue
		}
		i = start - 1
	}
	return Rest(&b, s, last)
}

// ColorAt is where the colour of a terminal with its bracket there starts and ends, also written out (\u001b[32m), or
// end 0. A logger writes one around a word.
func ColorAt(s string, bracket int) (start, end int) {
	for _, escape := range []string{"\033", `\u001b`, `\x1b`, `\e`, `\033`} {
		start = bracket - len(escape)
		if start < 0 || !strings.EqualFold(s[start:bracket], escape) {
			continue
		}
		end = Run(s, bracket+1, isColorByte)
		if end-bracket-1 <= maxColor && end < len(s) && s[end] == 'm' {
			return start, end + 1
		}
		break
	}
	return 0, 0
}

// maxColor is how much there is between the bracket of a colour and its m.
const maxColor = 20

func isColorByte(c byte) bool { return isDigit(c) || c == ';' }

// colorEnd is the end of the colour that starts there, or that same place.
func colorEnd(s string, at int) int {
	if at >= len(s) || (s[at] != '\033' && s[at] != '\\') {
		return at
	}
	if bracket := strings.IndexByte(s[at:min(len(s), at+7)], '['); bracket > 0 {
		if start, end := ColorAt(s, at+bracket); end > 0 && start == at {
			return end
		}
	}
	return at
}

// endsInColor says whether a colour ends right there: its m is not the letter of a word.
func endsInColor(s string, at int) bool {
	if at < 3 || s[at-1] != 'm' {
		return false
	}
	from := at - 2
	for from > 0 && at-2-from < maxColor && isColorByte(s[from]) {
		from--
	}
	if s[from] != '[' {
		return false
	}
	_, end := ColorAt(s, from)
	return end == at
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

// hideJWT hides a loose JWT, eyJ….eyJ….…, with an empty signature or not.
func hideJWT(s string) string {
	const head = "eyJ"
	var b strings.Builder
	last, at := 0, 0
	for {
		i := strings.Index(s[at:], head)
		if i < 0 {
			return Rest(&b, s, last)
		}
		i += at
		header := Run(s, i, IsNameByte)
		at = header
		if (i > 0 && IsNameByte(s[i-1]) && !endsInColor(s, i)) || !strings.HasPrefix(s[header:], "."+head) {
			continue
		}
		payload := Run(s, header+1, IsNameByte)
		if payload >= len(s) || s[payload] != '.' {
			continue
		}
		b.WriteString(s[last:i])
		b.WriteString(Redacted)
		last = Run(s, payload+1, IsNameByte)
		at = last
	}
}

// Rest finishes a text built in pieces; if nothing changed, it is the original one.
func Rest(b *strings.Builder, s string, last int) string {
	if last == 0 {
		return s
	}
	b.WriteString(s[last:])
	return b.String()
}
