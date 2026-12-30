package secrets

import (
	"strings"
	"unicode/utf8"
)

// fill stands for a byte of a secret: a letter for whoever reads the text, and a character that no text has.
const fill = "\ufdd0"

// Around is what read leaves of a text, without the tokens and the passwords of addresses, and with each other
// secret in it seen whole. read hides the values of a statement, and takes
// a number out of the middle of a secret (token=8S-4932-joRp…): what is left would no longer be known as one. rest hides
// what else is secret in what is left, and mark goes in the place of the secrets.
func Around(text string, names Names, read, rest func(string) string, mark string) string {
	whole := HidePasswords(HideTokens(text))
	out := read(whole)
	if out == whole {
		return out
	}
	filled := fillSecrets(whole, names)
	if filled == whole {
		return out
	}
	return markFilled(rest(read(filled)), mark)
}

// HasField says whether the text may have a field or a parameter.
func HasField(s string) bool { return strings.IndexByte(s, '=') >= 0 || strings.IndexByte(s, ':') >= 0 }

// fillSecrets fills every secret that has a number in it, so that nothing sees the number.
func fillSecrets(s string, names Names) string {
	if !HasField(s) {
		return s
	}
	s = HideParams(HideFields(s, names, cover), names, cover)
	return hideSpaced(s, names, isRead, func(value string) string { return strings.Repeat(fill, len(value)) })
}

// markFilled puts the mark in the place of each run of filled bytes.
func markFilled(s, mark string) string {
	var b strings.Builder
	last := 0
	for {
		at := strings.Index(s[last:], fill)
		if at < 0 {
			return Rest(&b, s, last)
		}
		b.WriteString(s[last : last+at])
		b.WriteString(mark)
		for last += at; strings.HasPrefix(s[last:], fill); {
			last += len(fill)
		}
	}
}

// cover fills a value but for what a quote, a bracket, a comma or a space in it says of the text around it. What is
// between quotes or brackets is all of it the secret's; with none, a word may be the statement's.
func cover(value string) string {
	if isNumber(value) {
		return value
	}
	opened := strings.TrimLeft(value, `\`)
	isWhole := opened != "" && strings.IndexByte(`"'[{`, opened[0]) >= 0
	var b strings.Builder
	for i := 0; i < len(value); {
		size := breakAt(value, i)
		if size > 0 {
			b.WriteString(value[i : i+size])
			i += size
			continue
		}
		end := i
		for end < len(value) && breakAt(value, end) == 0 {
			end++
		}
		if piece := value[i:end]; (isWhole && piece != "redacted") || strings.ContainsAny(piece, "0123456789") {
			b.WriteString(strings.Repeat(fill, len(piece)))
		} else {
			b.WriteString(piece)
		}
		i = end
	}
	return b.String()
}

// breakAt is the size of what is there, when it is a space or a mark of the text around a secret, or 0.
func breakAt(s string, i int) int {
	if s[i] < utf8.RuneSelf {
		if strings.IndexByte(" \t\n\v\f\r\"'`\\$()[]{}<>,;|*%?", s[i]) >= 0 {
			return 1
		}
		return 0
	}
	return BlankAt(s, i)
}

// HideWords hides what is under a secret name after a space (api_key: 8S-4932-…) when it can't be prose: a long word with
// letters and digits. Before a parenthesis, it is the name of a function.
func HideWords(s string, names Names) string {
	isSecret := func(value string, next byte) bool {
		return utf8.RuneCountInString(value) >= minSecret && next != '(' && strings.ContainsAny(value, "0123456789") &&
			strings.ContainsFunc(value, func(r rune) bool { return r < utf8.RuneSelf && isAlnum(byte(r)) && !isDigit(byte(r)) })
	}
	return hideSpaced(s, names, isSecret, func(string) string { return Redacted })
}

const minSecret = 16

// hideSpaced covers the values isOne accepts, among those of a secret name and one word.
func hideSpaced(s string, names Names, isOne func(value string, next byte) bool, cover Cover) string {
	var b strings.Builder
	last := 0
	for i := 0; i < len(s); {
		if !IsNameByte(s[i]) {
			i++
			continue
		}
		start := i
		i = Run(s, i, IsNameByte)
		at := skipBlanks(s, i)
		if at == len(s) || (s[at] != ':' && s[at] != '=') {
			continue
		}
		name := s[start:i]
		at = skipBlanks(s, at+1)
		i = at // the value may be the next name
		end := at
		for end < len(s) && breakAt(s, end) == 0 && strings.IndexByte(":=@&#", s[end]) < 0 {
			end++
		}
		var next byte
		if end < len(s) {
			next = s[end]
		}
		if end == at || !isOne(s[at:end], next) || !names.IsSecretName(name, Other) {
			continue
		}
		b.WriteString(s[last:at])
		b.WriteString(cover(s[at:end]))
		last, i = end, end
	}
	return Rest(&b, s, last)
}

// isRead says whether a statement would lose a number of the value: one that is not the end of a name (t1.token).
func isRead(value string, _ byte) bool {
	if isNumber(value) {
		return false
	}
	for i := range len(value) {
		if isDigit(value[i]) && (i == 0 || (value[i-1] != '.' && value[i-1] != '_' && !isAlnum(value[i-1]))) {
			return true
		}
	}
	return false
}

// isNumber says whether the value is only a number, as a statement writes it.
func isNumber(value string) bool {
	return value != "" && isDigit(value[0]) && bareKind(value) == Number && isDigit(value[len(value)-1])
}
