package secrets

import (
	"strings"
	"unicode/utf8"
)

// The password in the address of a connection: postgres://user:password@host/db.

// HidePasswords hides the passwords in the addresses of a text.
func HidePasswords(s string) string {
	if !strings.Contains(s, "://") {
		return s
	}
	if strings.Contains(s, invalidUserinfo) {
		s = hideRefused(s)
	}
	return hidePasswords(s)
}

// endsAddress is the size of the space there, or 0. U+0085 is part of the password: it is only a space for some languages.
func endsAddress(s string, i int) int {
	if strings.HasPrefix(s[i:], "\u0085") {
		return 0
	}
	return SizeOf(s, i, func(r rune) bool { return IsBlank(r) || r == '\n' || r == '\r' })
}

// addressEnd is where the address stops: at a space, a quote, <, > or one of also.
func addressEnd(s string, i int, also string) int {
	for i < len(s) && strings.IndexByte("\"'`<>", s[i]) < 0 && strings.IndexByte(also, s[i]) < 0 && endsAddress(s, i) == 0 {
		i++
	}
	return i
}

// isPort says whether what comes after the colon is a port, or nothing.
func isPort(s string, i int) bool {
	end := Run(s, i, isDigit)
	return end == len(s) || strings.IndexByte("/?#,;)]}\"'`<>", s[end]) >= 0 || endsAddress(s, end) > 0
}

// hidePasswords hides the password of scheme://user:password@host, which may have /, : and @ in it when the app did
// not encode it.
func hidePasswords(s string) string {
	var b strings.Builder
	last, end := 0, 0
	next := -1 // the @ that comes next, looked for only once
	for at := indexFrom(s, "://", 0); at < len(s); at = indexFrom(s, "://", at) {
		at += len("://")
		colon := addressEnd(s, at, "/?#@:")
		// [::1] is a host, and what comes after a host is its port
		if colon == len(s) || s[colon] != ':' || s[at] == '[' || isPort(s, colon+1) {
			continue
		}
		start := colon + 1
		if end < start {
			end = addressEnd(s, start, "")
		}
		if next < start {
			next = indexFrom(s, "@", start)
		}
		sign := next
		if sign >= end {
			if sign = spacedPassword(s, start); sign > start {
				b.WriteString(s[last:start])
				b.WriteString(Redacted)
				at, last = sign, sign
				continue
			}
			// no @ until the end of the address: no other one starts in it with a password
			at = end
			continue
		}
		for more := addressEnd(s, sign+1, "/?#@"); more < len(s) && s[more] == '@'; more = addressEnd(s, sign+1, "/?#@") {
			sign = more
		}
		at = sign
		if sign > start {
			b.WriteString(s[last:start])
			b.WriteString(Redacted)
			last = sign
		}
	}
	return Rest(&b, s, last)
}

// maxSpaced is how far the @ may be from the start of a password with a space in it, in characters.
const maxSpaced = 100

// spacedPassword is where a password with a space in it ends, which only a wrong address has: at the @, near and on the
// same line. -1 when there is none.
func spacedPassword(s string, start int) int {
	near := s[start:min(len(s), start+maxSpaced*utf8.UTFMax+1)]
	end := strings.IndexAny(near, "\n\"'`<>@")
	if end < 0 || near[end] != '@' || utf8.RuneCountInString(near[:end]) > maxSpaced {
		return -1
	}
	return start + end
}

// invalidUserinfo is what net/url says of an address whose password has a sign it does not accept, after the address:
// parse "postgres://shop:password@db/shop": net/url: invalid userinfo.
const invalidUserinfo = `": net/url: invalid userinfo`

// hideRefused hides that password, which may have in it what ends an address everywhere else.
func hideRefused(s string) string {
	var b strings.Builder
	last := 0
	for end := indexFrom(s, invalidUserinfo, 0); end < len(s); end = indexFrom(s, invalidUserinfo, end+1) {
		_, address, _ := strings.Cut(s[max(last, strings.LastIndex(s[:end], `parse "`)):end], "://")
		_, password, _ := strings.Cut(address, ":")
		if at := strings.LastIndexByte(password, '@'); at > 0 {
			start := end - len(password)
			b.WriteString(s[last:start])
			b.WriteString(Redacted)
			last = start + at
		}
	}
	return Rest(&b, s, last)
}

// indexFrom is where the mark is from there on, or the end of the text.
func indexFrom(s, mark string, from int) int {
	if at := strings.Index(s[from:], mark); at >= 0 {
		return from + at
	}
	return len(s)
}
