package fita

// An object with a query, turned into text: {"query":"select … = ?","bindings":["ana"],"time":0.5}. The query stays
// without its values, and the parameters go away (contract/driver_text.json, query_logs). With no statement in it, the
// text is the app's.

import (
	"strings"

	"fita.sh/go/internal/secrets"
)

// writtenField is a field with a query, or with its parameters, and where what it has starts and ends.
type writtenField struct {
	isQuery    bool
	start, end int
}

func hideQueryObjects(s string, mysql *dialect, first *sequence) string {
	// knex's has a rule of its own
	if strings.Contains(s, "__knexQueryUid") {
		return s
	}
	st := newStatements(s)
	var fields []writtenField
	hasQuery := false
	isAfter, last := first.of(s), 0
	for at := 0; at < len(s); {
		if !isAlnum(s[at]) {
			at++
			continue
		}
		end := runOf(s, at, isAlnum)
		field, ok := queryFieldAt(s, at, end, st)
		if ok && field.isQuery && isAfter(last, at) {
			break
		}
		if at = end; ok {
			last = field.end
			fields = append(fields, field)
			hasQuery = hasQuery || field.isQuery
			at = max(end, field.end)
		}
	}
	if !hasQuery {
		return s
	}
	var b strings.Builder
	end := 0
	for _, f := range fields {
		// each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
		value := s[f.start:f.end]
		if f.isQuery {
			v := values{text: value, mysql: mysql, unclosed: toTheEnd(value)}
			v.hideIn(0, len(value))
			value = v.done()
		} else if strings.TrimSpace(value) != "" {
			value = Redacted
		}
		b.WriteString(s[end:f.start])
		b.WriteString(value)
		end = f.end
	}
	return rest(&b, s, end)
}

// queryFieldAt reads the field whose name is s[start:end], when it is one of a query.
func queryFieldAt(s string, start, end int, st *statements) (f writtenField, ok bool) {
	if end-start > len("replacements") {
		return f, false
	}
	name := s[start:end]
	if f.isQuery = isQueryField(name); !f.isQuery && !isBind(name) {
		return f, false
	}
	// the quotes around the name are the same on both sides, with the backslashes of a JSON inside another
	open := start
	if open > 0 && (s[open-1] == '"' || s[open-1] == '\'') {
		for open--; open > 0 && s[open-1] == '\\'; open-- {
		}
	}
	if open > 0 && strings.IndexByte(",{([", s[open-1]) < 0 && spaceBefore(s, open) == 0 {
		return f, false
	}
	after, isClosed := strings.CutPrefix(s[end:], s[open:start])
	if !isClosed {
		return f, false
	}
	at := spacesEnd(s, len(s)-len(after), 4)
	switch {
	case strings.HasPrefix(s[at:], "=>"):
		at += 2
	case strings.HasPrefix(s[at:], ":"):
		at++
	default:
		return f, false
	}
	at = spacesEnd(s, at, 20)
	if mark := openingMark(s, at); mark != "" {
		f.start = at + len(mark)
		if f.isQuery && !st.startsAt(f.start, len(s)) {
			return f, false
		}
		if f.end = secrets.ClosingQuote(s, f.start, mark); f.end < 0 {
			f.end = len(s)
		} else {
			f.end -= len(mark)
		}
		return f, true
	}
	if f.isQuery || at == len(s) || strings.HasPrefix(s[at:], Redacted) {
		return f, false
	}
	if s[at] == '[' || s[at] == '{' {
		f.start, f.end = at+1, secrets.ClosingBracket(s, at)
		if last := f.end - 1; last > at && (s[last] == ']' || s[last] == '}') {
			f.end = last
		}
		return f, true
	}
	digits := at
	if s[at] == '-' {
		digits++
	}
	if digits == len(s) || !isDigit(s[digits]) {
		return f, false
	}
	f.start, f.end = at, runOf(s, digits, func(c byte) bool { return isWordChar(c) || c == '.' })
	return f, true
}

// openingMark is the quote that starts there, a backtick too, with the backslashes before it, or "".
func openingMark(s string, at int) string {
	end := runOf(s, at, func(c byte) bool { return c == '\\' })
	if end < len(s) && strings.IndexByte("\"'`", s[end]) >= 0 {
		return s[at : end+1]
	}
	return ""
}
