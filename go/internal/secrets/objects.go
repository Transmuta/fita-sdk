package secrets

// The object the app turned into text before sending it: a fmt.Sprintf("%+v", order), a json.Marshal in the
// message, the dump another language wrote. The field name is there, in the middle of the text, and the value goes by
// the same rule as the fields. The rule is the one in contract/redact.json, in objects_about.

import (
	"strings"
	"unicode/utf8"
)

// Cover gives what goes in the place of a value. nil is the mark, between the quotes the value had.
type Cover func(value string) string

// HideFields hides the value of each field with a secret name written in the text.
func HideFields(s string, p Names, cover Cover) string {
	var b strings.Builder
	last := 0
	for i := 0; i < len(s); {
		if !IsNameByte(s[i]) {
			i++
			continue
		}
		start := i
		i = Run(s, i, IsNameByte)
		value, stop, ok := fieldValue(s, start, i)
		// the name comes last: it costs the most, and almost no word of a text is a field
		if !ok || !p.IsSecretName(s[start:i], Other) {
			continue
		}
		end, hidden := HideValue(s, value, stop)
		if end == value {
			continue
		}
		if hidden == Redacted && !p.IsSecretName(s[start:i], bareKind(s[value:end])) {
			continue
		}
		b.WriteString(s[last:value])
		if cover != nil {
			hidden = cover(s[value:end])
		}
		b.WriteString(hidden)
		last, i = end, end
	}
	return Rest(&b, s, last)
}

// fieldValue says where the value of the field named s[start:end] starts, and what ends an unquoted value. ok is
// false when the word is not a field name: that is what tells an object from prose ("the token: expired yesterday").
func fieldValue(s string, start, end int) (value int, stop string, ok bool) {
	var before byte
	if start > 0 {
		before = s[start-1]
	}
	at := end
	mark := QuoteAt(s, end)
	quoted := mark != "" && before == mark[len(mark)-1]
	bracket := before == '[' && end < len(s) && s[end] == ']' // PHP's [name] =>
	if quoted {
		at += len(mark)
	} else if bracket {
		at++
	}
	at = skipBlanks(s, at)
	colon := false
	switch {
	case strings.HasPrefix(s[at:], "=>"):
		at += 2
	case at < len(s) && (s[at] == ':' || s[at] == '=') && !bracket:
		colon = s[at] == ':'
		at++
	default:
		return 0, "", false
	}
	// Token::New is a name in code, and token == x, a comparison
	if at < len(s) && (s[at] == ':' || s[at] == '=') {
		return 0, "", false
	}
	value = skipBlanks(s, at)
	if value == len(s) {
		return 0, "", false
	}
	// name:value with no space between them is how Go writes a map and a struct; name://, an address
	glued := colon && (value == at || s[at] != ' ') && !strings.HasPrefix(s[value:], "//")
	opened := opensField(before)
	if size := blankBefore(s, start); size > 0 && start > size {
		opened = opensField(s[start-size-1])
	}
	switch {
	case bracket:
		return value, "\r\n", true
	case quoted || (glued && (value == at || s[at] == '\t' || !opened)):
		return value, ",}] \r\n", true
	case glued:
		return value, ",}]\r\n", true // after an unusual space, the value may have one in it
	}
	return value, ",}])\r\n", opened || QuoteAt(s, value) != ""
}

// blankBefore is the size of the space inside a line that ends right before i, or 0.
func blankBefore(s string, i int) int {
	r, size := utf8.DecodeLastRuneInString(s[:i])
	if size == 0 || !IsBlank(r) {
		return 0
	}
	return size
}

// opensField are the characters that come before a field name.
func opensField(c byte) bool { return c == '{' || c == '[' || c == '(' || c == ',' }

// HideValue returns the end of the value that starts at start and what goes in its place.
func HideValue(s string, start int, stop string) (end int, hidden string) {
	if mark := QuoteAt(s, start); mark != "" {
		end = ClosingQuote(s, start+len(mark), mark)
		if end < 0 {
			return len(s), mark + Redacted // the text was cut in the middle of the value
		}
		return end, mark + Redacted + mark
	}
	if s[start] == '{' || s[start] == '[' {
		return ClosingBracket(s, start), Redacted
	}
	end = start
	for end < len(s) && strings.IndexByte(stop, s[end]) < 0 {
		end++
	}
	for end > start && s[end-1] == ' ' {
		end--
	}
	return end, Redacted
}

// QuoteAt is the quote that starts at i, with the backslashes of a JSON inside another, or "".
func QuoteAt(s string, i int) string {
	end := i
	for end < len(s) && s[end] == '\\' {
		end++
	}
	if end < len(s) && (s[end] == '"' || s[end] == '\'') {
		return s[i : end+1]
	}
	return ""
}

// ClosingQuote is the end of the text that starts at start: the same quote, with the same number of backslashes
// before it. -1 without it.
func ClosingQuote(s string, start int, mark string) int {
	quote, bars := mark[len(mark)-1], len(mark)-1
	for from := start; ; {
		i := strings.IndexByte(s[from:], quote)
		if i < 0 {
			return -1
		}
		i += from
		first := i
		for first > from && s[first-1] == '\\' {
			first--
		}
		if i-first == bars {
			return i + 1
		}
		from = i + 1
	}
}

// ClosingBracket is the end of the list or object that starts at start, not counting what is between quotes, or the
// end of the text.
func ClosingBracket(s string, start int) int {
	depth := 0
	for i := start; i < len(s); {
		switch s[i] {
		case '{', '[':
			depth++
		case '}', ']':
			if depth--; depth == 0 {
				return i + 1
			}
		case '"', '\'', '\\':
			mark := QuoteAt(s, i)
			if mark == "" {
				// backslashes without a quote: skip them all at once, or each one would read the remaining ones again
				i = Run(s, i, func(c byte) bool { return c == '\\' })
				continue
			}
			if i = ClosingQuote(s, i+len(mark), mark); i < 0 {
				return len(s)
			}
			continue
		}
		i++
	}
	return len(s)
}

func skipBlanks(s string, i int) int {
	for size := BlankAt(s, i); size > 0; size = BlankAt(s, i) {
		i += size
	}
	return i
}
