package fita

// The statement a library repeats in its error, with the values the app wrote in it by hand (contract/driver_text.json,
// statements). The statement stays, and its values go away. How a statement starts is in statement_start.go.

import (
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
)

// hideStatements hides the values in the statements of the text, one kind of library at a time.
func hideStatements(s string) string {
	for i := range frames {
		if strings.Contains(s, frames[i].start) {
			s = hideWritten(s, &frames[i])
		}
	}
	if strings.Contains(s, gormRows) {
		s = hideGorm(s)
	}
	if strings.Contains(s, dash) {
		s = hideBeforeDash(s)
	}
	if strings.Contains(s, "[") {
		s = hideInBrackets(s)
	}
	return s
}

// frame is what comes before a statement, and what may come after it.
type frame struct {
	start string
	ends  []string
}

var frames = []frame{
	{"[SQL: ", []string{"]\n", `]\n`}},                       // SQLAlchemy
	{"Failed query: ", []string{"\nparams: ", `\nparams: `}}, // Drizzle
	{"### SQL: ", []string{"\n###", `\n###`}},                // MyBatis
	{":\n", nil}, // Ruby's sqlite3
	{`:\n`, nil},
}

func toTheEnd(s string) func(int) int { return func(int) int { return len(s) } }

func hideWritten(s string, f *frame) string {
	seek := &seeker{text: s}
	st := newStatements(s)
	v := values{text: s, unclosed: toTheEnd(s)}
	for i := indexFrom(s, f.start, 0); i < len(s); {
		at := i + len(f.start)
		// after a colon, only when it is a statement, or what SQLite did not understand
		if f.ends != nil || st.startsAt(at, len(s)) || strings.HasSuffix(s[:i], `": syntax error`) {
			end := len(s)
			for _, mark := range f.ends {
				end = min(end, seek.next(mark, at))
			}
			at = v.hideIn(at, end)
		}
		i = indexFrom(s, f.start, at)
	}
	return v.done()
}

// gormRows is what GORM's logger writes before the statement, with the values of its parameters already in it:
// [1.5ms] [rows:0] INSERT INTO …, with a color or without. The contract does not have it, since it only exists in Go.
const gormRows = "[rows:"

func hideGorm(s string) string {
	for i := indexFrom(s, gormRows, 0); i < len(s); i = indexFrom(s, gormRows, i+1) {
		at := runOf(s, i+len(gormRows), func(c byte) bool { return isDigit(c) || c == '-' })
		if !strings.HasPrefix(s[at:], "]") {
			continue
		}
		at++
		if strings.HasPrefix(s[at:], "\033[") {
			at = min(len(s), indexFrom(s, "m", at)+1)
		}
		statement, reset := strings.CutSuffix(s[at:], "\033[0m")
		s = s[:at] + hideStatement(statement)
		if reset {
			s += "\033[0m"
		}
		break
	}
	return s
}

// hideStatement hides the values of a text that is only a statement.
func hideStatement(s string) string {
	v := values{text: s, unclosed: toTheEnd(s)}
	v.hideIn(0, len(s))
	return v.done()
}

// hideInBrackets hides the values in Spring's SQL […] and bad SQL grammar […], and Hibernate's [ERROR: …] [select …].
func hideInBrackets(s string) string {
	st := newStatements(s)
	v := values{text: s, bracket: true, unclosed: func(from int) int { return lastBracket(s, from) }}
	for i := indexFrom(s, "[", 0); i < len(s); {
		at, before := i+1, s[:i]
		if strings.HasSuffix(before, "SQL grammar ") ||
			(strings.HasSuffix(before, "SQL ") && !strings.HasSuffix(before, "executing SQL ")) ||
			(strings.HasSuffix(before, "] ") && st.startsAt(at, len(s))) {
			at = v.hideIn(at, len(s))
		}
		i = indexFrom(s, "[", at)
	}
	return v.done()
}

// dash is what knex writes between the statement and what the driver said.
const dash = " - "

// hideBeforeDash hides the values in knex's insert into … values ('ana') - duplicate key …, anywhere in the text.
func hideBeforeDash(s string) string {
	st := newStatements(s)
	dashAt := 0
	v := values{text: s, unclosed: func(from int) int {
		if from <= dashAt {
			return dashAt
		}
		return len(s)
	}}
	near := nearError{text: s, quote: -1}
	near.find(0)
	first := firstWord(s, 0)
	for at := 0; at < len(s); {
		// what the driver said ends before the first line of the stack
		end := stackStart(s, at)
		next := end + 1
		size := strings.LastIndex(s[at:end], dash)
		if size < 0 {
			at = next
			continue
		}
		dashAt = at + size
		if near.at < at {
			near.find(at)
		}
		// with the database's word that it is a statement, its first word is enough, or the wrong one
		isSure := near.at <= dashAt
		start := dashAt
		if isSure {
			if i := wholeWord(s, at, near.at, near.word); i >= 0 {
				start = i
			}
		}
		if first < at {
			first = firstWord(s, at)
		}
		for ; first < start; first = firstWord(s, first+1) {
			if startsWord(s, first) && (isSure || st.startsAt(first, dashAt)) {
				start = first
			}
		}
		at = next
		if start < dashAt {
			at = max(next, v.hideIn(start, dashAt))
		}
	}
	return v.done()
}

// stackStart is where the next line of the stack starts, or the end of the text: a line break, up to 20 spaces and at.
func stackStart(s string, at int) int {
	for ; at < len(s); at++ {
		size := 0
		if s[at] == '\n' {
			size = 1
		} else if strings.HasPrefix(s[at:], `\n`) {
			size = 2
		}
		if size == 0 {
			continue
		}
		i, n := at+size, 0
		for ; n < 20; n++ {
			space := spaceAt(s, i)
			if space == 0 {
				break
			}
			i += space
		}
		if n > 0 && strings.HasPrefix(s[i:], "at ") {
			return at
		}
	}
	return len(s)
}

// startsWord says whether a word may start there: not in the middle of another one, but right after a line break
// written out.
func startsWord(s string, at int) bool {
	return at == 0 || !querytext.InWord(s[at-1]) || (at > 1 && s[at-2] == '\\' && strings.IndexByte("nrt", s[at-1]) >= 0)
}

// wholeWord is the first place of the word between at and end, or -1.
func wholeWord(s string, at, end int, word string) int {
	if word == "" {
		return -1
	}
	for i := at; i < end; i++ {
		size := strings.Index(s[i:end], word)
		if size < 0 {
			break
		}
		i += size
		if after := i + len(word); startsWord(s, i) && (after >= end || !querytext.InWord(s[after])) {
			return i
		}
	}
	return -1
}

// nearError is the next dash followed by what a database says of a statement it did not understand, which it repeats
// from the word that is wrong: near "selec": syntax error.
type nearError struct {
	text  string
	at    int    // where the dash is, or the end of the text
	word  string // the word that is wrong
	quote int    // the first quote or line break from the last dash on
}

// maxNear is how far the word is from the dash, in characters.
const maxNear = 250

func (n *nearError) find(from int) {
	s := n.text
	for n.at = indexFrom(s, dash, from); n.at < len(s); n.at = indexFrom(s, dash, n.at+1) {
		if n.quote < n.at {
			size := strings.IndexAny(s[n.at:], "\n'\"")
			if size < 0 {
				break
			}
			n.quote = n.at + size
		}
		if s[n.quote] == '\n' {
			continue
		}
		before, ok := strings.CutSuffix(strings.TrimSuffix(s[n.at:n.quote], `\`), " near ")
		if ok && len(before) > 1 && atMost(before, maxNear) {
			from = n.quote + 1
			end := runOf(s, from, func(c byte) bool { return isLower(c|0x20) || c == '_' })
			n.word = s[from:min(end, from+100)]
			return
		}
	}
	n.at = len(s)
}

// values hides the values of the statements it is told of, in order.
type values struct {
	text string
	// bracket says that the statement ends at the bracket that closes it
	bracket bool
	// unclosed is where a value that never closes ends
	unclosed func(from int) int
	b        strings.Builder
	last     int
}

func (v *values) done() string { return rest(&v.b, v.text, v.last) }

func (v *values) cover(from, to int) {
	v.b.WriteString(v.text[v.last:from])
	v.b.WriteString(Redacted)
	v.last = to
}

// hideIn hides the values that start between from and to, or up to the bracket that closes, and says where it stopped.
func (v *values) hideIn(from, to int) int {
	s, depth := v.text, 1
	for at := from; at < to; {
		end := at + 1
		switch c := s[at]; {
		case c == '[':
			depth++
		case c == ']':
			if depth--; depth == 0 && v.bracket {
				return end
			}
		case c == '\'' || c == '"':
			end = v.hideQuoted(at)
		case c == '\\':
			if end < len(s) && strings.IndexByte("nrt", s[end]) >= 0 {
				end++
			}
		case c == '$' && querytext.DollarTag(s, at) > at:
			end = v.hideDollar(at, querytext.DollarTag(s, at))
		case (c == '$' || c == '?' || c == ':') && end < len(s) && isDigit(s[end]):
			end = runOf(s, end, isDigit)
			if c == ':' && at > from && querytext.InWord(s[at-1]) { // a[1:3]
				end = querytext.NumberEnd(s, at+1)
				v.cover(at+1, end)
			}
		case isNumber(s, at):
			end = querytext.NumberEnd(s, at)
			v.cover(at, end)
		case c == '#' && isNumber(s, end):
			end = querytext.NumberEnd(s, end)
			v.cover(at+1, end)
		case querytext.IsWordByte(c):
			end = runOf(s, at, querytext.IsWordByte)
			if end+1 < len(s) && s[end] == '.' && isDigit(s[end+1]) {
				end = runOf(s, end+1, isWordChar)
			} else if c == '$' && s[end-1] == '$' && end-at > 1 {
				end = v.hideDollar(at, end)
			}
		}
		at = end
	}
	return max(to, v.last)
}

// isNumber says whether a number starts there.
func isNumber(s string, at int) bool {
	return at < len(s) && (isDigit(s[at]) || (s[at] == '.' && at+1 < len(s) && isDigit(s[at+1])))
}

// hideDollar hides a text between two $tag$, with the marks.
func (v *values) hideDollar(at, end int) int {
	tag := v.text[at:end]
	if size := strings.Index(v.text[end:], tag); size >= 0 {
		end += size + len(tag)
	} else {
		end = v.unclosed(end)
	}
	v.cover(at, end)
	return end
}

// hideQuoted hides the value of the quote at open, and says what comes after it.
func (v *values) hideQuoted(open int) int {
	s, from := v.text, open+1
	single := s[open] == '\''
	var end int
	switch {
	case single:
		end = singleEnd(s, from)
	case open > 0 && s[open-1] == '\\':
		end = indexFrom(s, `\"`, from)
	default:
		end = indexFrom(s, `"`, from)
	}
	if end == len(s) {
		// the quote that ends a %q, with nothing after it
		if runOf(s, from, func(c byte) bool { return !querytext.InWord(c) }) == len(s) {
			return end
		}
		end = v.unclosed(from)
	}
	if end > from && (single || !querytext.IsName(s[from:end])) {
		v.cover(from, end)
	}
	if strings.HasPrefix(s[end:], `\"`) {
		end++
	}
	if end < len(s) && s[end] == s[open] {
		end++
	}
	return end
}

// singleEnd is the end of a value between single quotes: two of them and \' are part of it, and so is one before a
// letter.
func singleEnd(s string, at int) int {
	for ; at < len(s); at++ {
		switch {
		case s[at] == '\\' || (s[at] == '\'' && strings.HasPrefix(s[at+1:], "'")):
			at++
		case s[at] == '\'' && querytext.Closes(s, at):
			return at
		}
	}
	return len(s)
}

// lastBracket is for a quote that never closes: the statement goes up to the last bracket, and what the database said
// stays.
func lastBracket(s string, from int) int {
	// in a text that was cut, the bracket may be the value's
	if strings.HasSuffix(s, "…") {
		return len(s)
	}
	at := strings.LastIndex(s[from:], "]; ")
	if at < 0 {
		at = strings.LastIndexByte(s[from:], ']')
	}
	if at < 0 || (strings.HasPrefix(s[from:], Redacted) && at == len(Redacted)-1) {
		return len(s)
	}
	return from + at
}

// charAt is the size of the character that starts there.
func charAt(s string, i int) int {
	_, size := utf8.DecodeRuneInString(s[i:])
	return size
}
