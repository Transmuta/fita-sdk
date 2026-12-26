package fita

// The object the app turned into text before sending it: a fmt.Sprintf("%+v", order), a json.Marshal in the
// message, the dump another language wrote. The field name is there, in the middle of the text, and the value goes by
// the same rule as the fields (isSecretName). The rule is the one in contract/redact.json, in objects_about.
//
// It is a single pass, forward only, with no regular expression: the cost is linear on a text that comes from outside.

import "strings"

// redactObjects hides the value of each field with a secret name written in the text.
func (p *policy) redactObjects(s string) string {
	var b strings.Builder
	last := 0
	for i := 0; i < len(s); {
		if !isNameByte(s[i]) {
			i++
			continue
		}
		start := i
		i = runOf(s, i, isNameByte)
		value, stop, ok := fieldValue(s, start, i)
		// the name comes last: it costs the most, and almost no word of a text is a field
		if !ok || !p.isSecretName(s[start:i], otherValue) {
			continue
		}
		end, hidden := hideValue(s, value, stop)
		if end == value {
			continue
		}
		if hidden == Redacted && !p.isSecretName(s[start:i], bareKind(s[value:end])) {
			continue
		}
		b.WriteString(s[last:value])
		b.WriteString(hidden)
		last, i = end, end
	}
	return rest(&b, s, last)
}

// fieldValue says where the value of the field named s[start:end] starts, and what ends an unquoted value. ok is
// false when the word is not a field name: that is what tells an object from prose ("the token: expired yesterday").
func fieldValue(s string, start, end int) (value int, stop string, ok bool) {
	var before byte
	if start > 0 {
		before = s[start-1]
	}
	at := end
	mark := quoteAt(s, end)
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
	// name:value with nothing between them is how Go writes a map and a struct; name://, an address
	glued := colon && value == at && !strings.HasPrefix(s[value:], "//")
	opened := opensField(before) || (before == ' ' && start >= 2 && opensField(s[start-2]))
	switch {
	case bracket:
		return value, "\r\n", true
	case quoted || glued:
		return value, ",}] \r\n", true
	}
	return value, ",}])\r\n", opened || quoteAt(s, value) != ""
}

// opensField are the characters that come before a field name.
func opensField(c byte) bool { return c == '{' || c == '[' || c == '(' || c == ',' }

// hideValue returns the end of the value that starts at start and what goes in its place.
func hideValue(s string, start int, stop string) (end int, hidden string) {
	if mark := quoteAt(s, start); mark != "" {
		end = closingQuote(s, start+len(mark), mark)
		if end < 0 {
			return len(s), mark + Redacted // the text was cut in the middle of the value
		}
		return end, mark + Redacted + mark
	}
	if s[start] == '{' || s[start] == '[' {
		return closingBracket(s, start), Redacted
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

// quoteAt is the quote that starts at i, with the backslashes of a JSON inside another, or "".
func quoteAt(s string, i int) string {
	end := i
	for end < len(s) && s[end] == '\\' {
		end++
	}
	if end < len(s) && (s[end] == '"' || s[end] == '\'') {
		return s[i : end+1]
	}
	return ""
}

// closingQuote is the end of the text that starts at start: the same quote, with the same number of backslashes
// before it. -1 without it.
func closingQuote(s string, start int, mark string) int {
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

// closingBracket is the end of the list or object that starts at start, not counting what is between quotes, or the
// end of the text.
func closingBracket(s string, start int) int {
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
			mark := quoteAt(s, i)
			if mark == "" {
				// backslashes without a quote: skip them all at once, or each one would read the remaining ones again
				i = runOf(s, i, func(c byte) bool { return c == '\\' })
				continue
			}
			if i = closingQuote(s, i+len(mark), mark); i < 0 {
				return len(s)
			}
			continue
		}
		i++
	}
	return len(s)
}

func skipBlanks(s string, i int) int {
	for i < len(s) && s[i] == ' ' {
		i++
	}
	return i
}
