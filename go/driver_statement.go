package fita

// The statement a library repeats in its error, with the values the app wrote in it by hand (contract/driver_text.json,
// statements). The statement stays, and its values go away. How a statement starts is in statement_start.go.

import (
	"slices"
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
	"fita.sh/go/internal/secrets"
)

// hideStatements hides the values in the statements of the text, one kind of library at a time.
func hideStatements(s string, mysql *dialect, first *sequence) string {
	for i := range frames {
		if strings.Contains(s, frames[i].start) {
			s = hideWritten(s, &frames[i], mysql, first)
		}
	}
	if strings.Contains(s, dash) || errorSaid(s, 0) < len(s) {
		s = hideBeforeError(s, mysql, first, false)
	}
	if strings.Contains(s, "[") {
		s = hideInBrackets(s, mysql, first)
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

func hideWritten(s string, f *frame, mysql *dialect, first *sequence) string {
	seek := &seeker{text: s}
	st := newStatements(s)
	v := values{text: s, mysql: mysql, unclosed: toTheEnd(s)}
	isAfter, last := first.of(s), 0
	for i := indexFrom(s, f.start, 0); i < len(s) && !isAfter(last, i); {
		at := i + len(f.start)
		// after a colon, only when it is a statement, or what SQLite did not understand
		if f.ends != nil || st.startsAt(at, len(s)) || strings.HasSuffix(s[:i], `": syntax error`) {
			end := len(s)
			for _, mark := range f.ends {
				end = min(end, seek.next(mark, at))
			}
			at = v.hideIn(at, end)
		}
		last = at
		i = indexFrom(s, f.start, at)
	}
	return v.done()
}

// hideStatement hides the values of a text that is only a statement, or a piece of one.
func hideStatement(s string) string {
	v := values{text: s, unclosed: toTheEnd(s)}
	v.hideIn(0, len(s))
	return v.done()
}

// hideInBrackets hides the values in Spring's SQL […] and bad SQL grammar […], and Hibernate's [ERROR: …] [select …].
func hideInBrackets(s string, mysql *dialect, first *sequence) string {
	st := newStatements(s)
	v := values{text: s, mysql: mysql, bracket: true, unclosed: func(from int) int { return lastBracket(s, from) }}
	isAfter, last := first.of(s), 0
	for i := indexFrom(s, "[", 0); i < len(s); {
		at, before := i+1, s[:i]
		if strings.HasSuffix(before, "SQL grammar ") ||
			(strings.HasSuffix(before, "SQL ") && !strings.HasSuffix(before, "executing SQL ")) ||
			(strings.HasSuffix(before, "] ") && st.startsAt(at, len(s))) {
			if isAfter(last, i) {
				break
			}
			at = v.hideIn(at, len(s))
			last = at
		}
		i = indexFrom(s, "[", at)
	}
	return v.done()
}

// dash is what knex writes between the statement and what the driver said.
const dash = " - "

// errorSaid is where the next colon before what a database says is, or the end of the text: Go writes it between the
// statement and the error (fmt.Errorf("%s: %w", query, err)), as in insert …: Error 1062 (23000): Duplicate entry ….
func errorSaid(s string, from int) int {
	for at := indexFrom(s, ": ", from); at < len(s); at = indexFrom(s, ": ", at+1) {
		if isDatabaseError(s[at+len(": "):]) {
			return at
		}
	}
	return len(s)
}

var databaseErrors = []string{
	"ERROR: ", "pq: ", "SQLSTATE[", "SQL logic error", `near "`, "no such table: ", "no such column: ",
	"UNIQUE constraint failed", "NOT NULL constraint failed", "CHECK constraint failed", "FOREIGN KEY constraint failed",
}

func isDatabaseError(s string) bool {
	if s == "" || strings.IndexByte("EpSnUNCF", s[0]) < 0 {
		return false
	}
	for _, start := range databaseErrors {
		if strings.HasPrefix(s, start) {
			return true
		}
	}
	if code, ok := strings.CutPrefix(s, "ERROR "); ok {
		return isRun(code, 4, isDigit) && strings.HasPrefix(code[4:], " ")
	}
	code, ok := strings.CutPrefix(s, "Error ")
	if !ok || !isRun(code, 4, isDigit) {
		return false
	}
	after := code[4:]
	if state, ok := strings.CutPrefix(after, " ("); ok && isRun(state, 5, isWordChar) && state[5:] != "" && state[5] == ')' {
		after = state[len("23000)"):]
	}
	return strings.HasPrefix(after, ": ")
}

// isRun says whether the text starts with that many bytes of a kind.
func isRun(s string, size int, in func(byte) bool) bool {
	return len(s) >= size && runOf(s[:size], 0, in) == size
}

// hideBeforeError hides the values in knex's insert into … values ('ana') - duplicate key …, anywhere in the text, and
// in the same with a colon in the place of the dash, when what comes after it is a database's error. The statement ends
// at the last such colon or, with none after its start, at the last dash; with toLast, at the later of the two.
func hideBeforeError(s string, mysql *dialect, before *sequence, toLast bool) string {
	st := newStatements(s)
	stop := 0
	v := values{text: s, mysql: mysql, unclosed: func(from int) int {
		if from <= stop {
			return stop
		}
		return len(s)
	}}
	near := nearError{text: s, quote: -1}
	near.find(0)
	first, said := firstWord(s, 0), errorSaid(s, 0)
	isAfter := before.of(s)
	for at := 0; at < len(s); {
		// what the driver said ends before the first line of the stack
		end := stackStart(s, at)
		next := end + 1
		dashAt, colon := -1, -1
		if size := strings.LastIndex(s[at:end], dash); size >= 0 {
			dashAt = at + size
		}
		for ; said < end; said = errorSaid(s, said+1) {
			if said >= at {
				colon = said
			}
		}
		last := max(dashAt, colon)
		if last < 0 {
			at = next
			continue
		}
		if near.at < at {
			near.find(at)
		}
		// with the database's word that it is a statement, its first word is enough, or the wrong one
		start, isSure := last, false
		if near.at <= last {
			if i := wholeWord(s, at, near.at, near.word); i >= 0 {
				start = i
			}
			isSure = strings.HasPrefix(s[near.at:], dash)
		}
		if first < at {
			first = firstWord(s, at)
		}
		for ; first < start; first = firstWord(s, first+1) {
			if startsWord(s, first) && (isSure || st.startsAt(first, last)) {
				start = first
			}
		}
		if stop = last; !toLast && colon > start {
			stop = colon
		}
		if start < stop {
			if isAfter(at, start) {
				break
			}
			next = max(next, v.hideIn(start, stop))
		}
		at = next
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
	return at == 0 || !querytext.InWord(s[at-1]) || spaceBefore(s, at) > 0 || (at > 1 && s[at-2] == '\\' && strings.IndexByte("nrt", s[at-1]) >= 0)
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
		if after := i + len(word); startsWord(s, i) && (after >= end || !querytext.InWord(s[after]) || spaceAt(s, after) > 0) {
			return i
		}
	}
	return -1
}

// nearError is the next dash, or colon, followed by what a database says of a statement it did not understand, which it
// repeats from the word that is wrong: near "selec": syntax error.
type nearError struct {
	text  string
	at    int    // where the dash or the colon is, or the end of the text
	word  string // the word that is wrong
	quote int    // the first quote or line break from the last dash on
}

// maxNear is how far the word is from the dash, in characters.
const maxNear = 250

// beforeNear is where the next dash, or colon and a database's error, is.
func beforeNear(s string, at int) int {
	for ; at+2 < len(s); at++ {
		if s[at] == ' ' && strings.HasPrefix(s[at:], dash) {
			return at
		}
		if s[at] != ':' || s[at+1] != ' ' {
			continue
		}
		after := s[at+2:]
		if strings.HasPrefix(after, "ERROR") || strings.HasPrefix(after, "pq: ") || strings.HasPrefix(after, "near ") ||
			(strings.HasPrefix(after, "Error ") && len(after) > 6 && isDigit(after[6])) {
			return at
		}
	}
	return len(s)
}

func (n *nearError) find(from int) {
	s := n.text
	for n.at = beforeNear(s, from); n.at < len(s); n.at = beforeNear(s, n.at+1) {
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
		if ok && before != "" && atMost(before, maxNear) {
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
	text  string
	mysql *dialect
	// bracket says that the statement ends at the bracket that closes it
	bracket bool
	// log says that it is the log of a query, with its parameters written after it, and how long it took
	log bool
	// texts is for an ORM that writes its values between double quotes, unless its names are
	texts bool
	// first is where the statement starts, and stop, where hideIn goes to
	first, stop int
	// mark is where the next placeholder is
	mark int
	// table is where the name of the next table is
	table querytext.Table
	// unclosed is where a value that never closes ends
	unclosed func(from int) int
	b        strings.Builder
	last     int
}

func (v *values) done() string { return rest(&v.b, v.text, v.last) }

func (v *values) cover(from, to int) {
	if from = max(from, v.last); to <= from {
		return
	}
	v.b.WriteString(v.text[v.last:from])
	v.b.WriteString(Redacted)
	v.last = to
}

// hideIn hides the values that start between from and to, or up to the bracket that closes, and says where it stopped.
func (v *values) hideIn(from, to int) int { return v.hideFrom(from, from, to) }

// hideFrom is the same for a statement that starts before from, at first.
func (v *values) hideFrom(first, from, to int) int {
	v.first, v.stop = first, to
	s, depth, end := v.text, 1, from
	for at := from; at < to; at = end {
		end = at + 1
		switch c := s[at]; {
		case v.log && ((c == '[' || c == '{') && opensParameters(s, at) || (c == '[' && v.isLabelled(at))):
			end = v.hideParameters(end)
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
			end = v.hideNumber(at)
		case c == '#' && isNumber(s, end):
			end = v.hideNumber(end)
		case spaceAt(s, at) > 0:
			end = at + spaceAt(s, at)
		case querytext.WordEnd(s, at) > at:
			end = querytext.WordEnd(s, at)
			if end+1 < len(s) && s[end] == '.' && isDigit(s[end+1]) {
				end = runOf(s, end+1, isWordChar)
			} else if c == '$' && s[end-1] == '$' && end-at > 1 {
				end = v.hideDollar(at, end)
			}
		}
	}
	return max(to, end)
}

// quotesTexts says whether what is between double quotes in the statement is a value, and never a name: in MySQL, where
// the name of the table is between backticks (GORM on SQLite), and in an ORM whose names are not between them.
func (v *values) quotesTexts() bool {
	if v.table.Before(v.text, v.first); v.table.At < v.stop && v.table.Quote == '`' {
		return true
	}
	return (v.texts && (v.table.At >= v.stop || v.table.Quote != '"')) || v.mysql.isMySQL()
}

func (v *values) hideNumber(at int) int {
	if v.log {
		if end := tookEnd(v.text, at); end > at {
			return end
		}
	}
	end := querytext.NumberEnd(v.text, at)
	v.cover(at, end)
	return end
}

// tookEnd is where how long a query took ends (0.5ms, 12.3µs), or 0 when it is another number.
func tookEnd(s string, at int) int {
	end := runOf(s, at, isDigit)
	if end == at {
		return 0
	}
	if end+1 < len(s) && s[end] == '.' && isDigit(s[end+1]) {
		end = runOf(s, end+1, isDigit)
	}
	for _, unit := range []string{"ms", "us", "µs", "μs", "ns", "s"} {
		if strings.HasPrefix(s[end:], unit) && (end+len(unit) == len(s) || !querytext.InWord(s[end+len(unit)])) {
			return end + len(unit)
		}
	}
	return 0
}

// opensParameters says whether what opens there, after a space, is the list or the object with the parameters:
// [["email", "ana"]], ["ana", 7], {"bindings": […]}. A name of SQL Server is between brackets too, and starts with a
// letter: from [users].
func opensParameters(s string, at int) bool {
	if at == 0 || spaceBefore(s, at) == 0 {
		return false
	}
	i, n := at+1, 0
	for size := 0; n < 20; n, i = n+1, i+size {
		if size = spaceAt(s, i); size == 0 {
			break
		}
	}
	if i == len(s) {
		return false
	}
	quote := strings.TrimPrefix(s[i:], `\`)
	isQuote := quote != "" && (quote[0] == '"' || quote[0] == '\'')
	if s[at] == '{' || isQuote {
		return isQuote
	}
	return (quote != "" && quote[0] == '`') || isDigit(s[i]) || strings.IndexByte("[{(<~%#-", s[i]) >= 0 ||
		len(places{i}.one(s, "nil", "null", "none", "true", "false").whole(s)) > 0
}

var labels = []string{"args", "bindArgs", "arguments", "params", "parameters", "bindings"}

// isLabelled says whether the bracket opens the list a mobile app writes after a query that waits for its parameters,
// whose values may have no quotes: … = ? args: [ana, 41].
func (v *values) isLabelled(at int) bool {
	s := v.text
	end := spacesBefore(s, at, 2)
	for _, mark := range []string{"=>", ":", "="} {
		if before, ok := strings.CutSuffix(s[:end], mark); ok {
			end = spacesBefore(s, len(before), 2)
			break
		}
	}
	isLabel := slices.ContainsFunc(labels, func(label string) bool {
		start := end - len(label)
		return start > v.first && !isWordChar(s[start-1]) && strings.EqualFold(s[start:end], label)
	})
	if !isLabel {
		return false
	}
	if v.mark < v.first {
		v.mark = len(s)
		if found := placeholder.FindStringIndex(s[v.first:]); found != nil {
			v.mark = v.first + found[0]
		}
	}
	return v.mark < at
}

// spacesBefore is where the spaces that end right before i start, up to that many.
func spacesBefore(s string, i, most int) int {
	for range most {
		i -= spaceBefore(s, i)
	}
	return i
}

// spaceBefore is the size of the space that ends right before i, or 0.
func spaceBefore(s string, i int) int {
	r, size := utf8.DecodeLastRuneInString(s[:i])
	if !querytext.IsSpace(r) {
		return 0
	}
	return size
}

// hideParameters hides the parameters that open right before from, up to what closes the last of them in the line, or in
// the text for the ones in more than one. Past the end of the statement too: what looks like one may be in a parameter.
func (v *values) hideParameters(from int) int {
	s, closing := v.text, byte(']')
	if s[from-1] == '{' {
		closing = '}'
	}
	line := len(s)
	if from < len(s) && spaceAt(s, from) == 0 {
		line = indexFrom(s, "\n", from)
	}
	end := line
	if at := strings.LastIndexByte(s[from:line], closing); at >= 0 {
		end = from + at
	}
	v.cover(from, end)
	return min(end+1, len(s))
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
	isText := s[open] == '\'' || v.quotesTexts()
	isEscaped := s[open] == '"' && open > 0 && s[open-1] == '\\'
	var end int
	switch {
	case isEscaped && isText:
		// in a JSON, a quote of the value has more backslashes than the one that ends it
		mark := open
		for ; mark > 0 && s[mark-1] == '\\'; mark-- {
		}
		if end = secrets.ClosingQuote(s, from, s[mark:from]); end < 0 {
			end = len(s)
		} else {
			end -= from - mark
		}
	case isEscaped:
		for end = indexFrom(s, `\"`, from); end < len(s) && end > from && s[end-1] == '\\'; end-- {
		}
	case isText:
		end = textEnd(s, from, s[open])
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
	if isText || !querytext.IsName(s[from:end]) {
		v.cover(from, end)
	}
	if isEscaped {
		end = runOf(s, end, func(c byte) bool { return c == '\\' })
	}
	if end < len(s) && s[end] == s[open] {
		end++
	}
	return end
}

// textEnd is the end of a value between quotes: two of them and \' are part of it, and so is one before a letter.
func textEnd(s string, at int, quote byte) int {
	if querytext.IsEscapeMark(s, at, quote) {
		return at + 1
	}
	for ; at < len(s); at++ {
		switch {
		case s[at] == '\\' || (s[at] == quote && at+1 < len(s) && s[at+1] == quote):
			at++
		case s[at] == quote && querytext.Closes(s, at):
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
