package secrets

import "strings"

// IsSpace is what may come before a secret: any of them, a line break, or one of the old separators of ASCII.
func IsSpace(r rune) bool {
	return IsBlank(r) || r == '\n' || r == '\r' || (r >= 0x1c && r <= 0x1f)
}

// StartAt is the size of the space that starts at i and may come before a secret, or 0.
func StartAt(s string, i int) int { return SizeOf(s, i, IsSpace) }

// HideParams hides the value of a parameter with a secret's name: at the start of the text or after ?, &, ; or
// a space, up to the &, the #, the quote or the space. The start matters: OpenTelemetry records the query without
// the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
func HideParams(s string, p Names, cover Cover) string {
	var b strings.Builder
	last, at := 0, 0
	for {
		end := Run(s, at, IsNameByte)
		if end < len(s) && s[end] == '=' && isSecretParam(s[at:end]) && !alreadyHidden(s, end+1) {
			if stop := ParamEnd(s, end+1); p.IsSecretParam(s[at:end], s[end+1:stop]) {
				b.WriteString(s[last : end+1])
				if cover != nil {
					b.WriteString(cover(s[end+1 : stop]))
				} else {
					b.WriteString(Redacted)
				}
				last, end = stop, stop
			}
		}
		for at = -1; end < len(s); end++ {
			if size := StartAt(s, end); size > 0 {
				at = end + size
				break
			}
			if strings.IndexByte("?&;", s[end]) >= 0 {
				at = end + 1
				break
			}
		}
		if at < 0 {
			return Rest(&b, s, last)
		}
	}
}

// alreadyHidden says whether the value that starts at i was already Redacted as the field of an object: it is between
// quotes, or is a whole [redacted]. Without this, {id=7, senha=x, nome=Ana} would lose the comma.
func alreadyHidden(s string, i int) bool {
	if QuoteAt(s, i) != "" {
		return true
	}
	after, ok := strings.CutPrefix(s[i:], Redacted)
	return ok && (after == "" || strings.IndexByte(`,}])"'&#`, after[0]) >= 0 || EndsValue(after[0]))
}

// IsNameByte are the characters of a parameter name, and those of a JWT: letter, digit, hyphen and underscore.
func IsNameByte(c byte) bool { return isAlnum(c) || c == '-' || c == '_' }

// Run returns where the Run of bytes that starts at i ends.
func Run(s string, i int, in func(byte) bool) int {
	for i < len(s) && in(s[i]) {
		i++
	}
	return i
}
