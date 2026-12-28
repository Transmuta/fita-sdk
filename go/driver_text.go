package fita

// What a driver writes in a text and never leaves the app (contract/driver_text.json): the password in a connection
// address (postgres://shop:password@db/shop), the values of the row that a database quotes in the message of its error
// (Key (email)=(…) already exists.), and those of the statement a library repeats beside it (driver_statement.go). The
// app repeats that text in its own errors and logs, so it is looked for in every text, and no option lets it through.
//
// What says where it broke stays: the user and the host of the address, the constraint, the table and the columns.
//
// Each search goes only forward, and remembers what it found: the text comes from outside.

import (
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
)

// The characters that say what a text may have. Most have none, and cost one pass over their bytes.
const (
	hasColon = 1 << iota
	hasQuote
	hasDoubleQuote
	hasParenthesis
	hasBrace
	hasBracket
	hasLine
	hasBackslash
	hasDash
	hasQ
	hasDollar
	hasBacktick
)

var signs = [256]uint16{
	':': hasColon, '\'': hasQuote, '"': hasDoubleQuote, '(': hasParenthesis, '{': hasBrace, '[': hasBracket, '\n': hasLine,
	'\\': hasBackslash, '-': hasDash, 'Q': hasQ, '$': hasDollar, '`': hasBacktick,
}

func signsOf(text string) uint16 {
	var has uint16
	for i := 0; i < len(text); i++ {
		has |= signs[text[i]]
	}
	return has
}

// hideDriverText is the text without the passwords and the values a driver wrote in it.
func hideDriverText(text string) string {
	has := signsOf(text)
	if has == 0 {
		return text
	}
	if has&hasColon != 0 && strings.Contains(text, "://") {
		if strings.Contains(text, invalidUserinfo) {
			text = hideRefused(text)
		}
		text = hidePasswords(text)
	}
	if has&(hasColon|hasBracket|hasDash) != 0 {
		text = hideStatements(text)
		has = signsOf(text)
	}
	for i := range sentences {
		if s := &sentences[i]; has&s.sign != 0 && strings.Contains(text, s.start) {
			text = hideSentence(text, s)
		}
	}
	if has&(hasLine|hasBackslash) != 0 {
		text = hideLines(text)
	}
	return text
}

// seeker looks for marks in one text, always forward: a mark already found further on, or that is in no other place,
// is not looked for again. Without this, a text with the same beginning thousands of times would be read to the end
// each time.
type seeker struct {
	text  string
	found map[string]int
}

// next is where the mark is from there on, or the end of the text.
func (s *seeker) next(mark string, from int) int {
	at, ok := s.found[mark]
	if !ok || at < from {
		at = indexFrom(s.text, mark, from)
		if s.found == nil {
			s.found = map[string]int{}
		}
		s.found[mark] = at
	}
	return at
}

// lineEnd is where the line ends. In a text written with %q, the line break is a backslash and an n.
func (s *seeker) lineEnd(from int) int { return min(s.next("\n", from), s.next(`\n`, from)) }

// lastOfLine is the last mark of the line, or the end of the text: a value may have a line break in it.
func (s *seeker) lastOfLine(mark string, from int) int {
	// the mark can go over the end of the line: what counts is where it starts
	end := min(len(s.text), s.lineEnd(from)+len(mark)-1)
	if at := strings.LastIndex(s.text[from:end], mark); at >= 0 {
		return from + at
	}
	return len(s.text)
}

// indexFrom is where the mark is from there on, or the end of the text.
func indexFrom(s, mark string, from int) int {
	if at := strings.Index(s[from:], mark); at >= 0 {
		return from + at
	}
	return len(s)
}

// ----- the address -----

// addressEnd is where the address stops: at a space, a quote, <, > or one of also.
func addressEnd(s string, i int, also string) int {
	for i < len(s) && strings.IndexByte("\"'`<>", s[i]) < 0 && strings.IndexByte(also, s[i]) < 0 && spaceAt(s, i) == 0 {
		i++
	}
	return i
}

// isPort says whether what comes after the colon is a port, or nothing.
func isPort(s string, i int) bool {
	end := runOf(s, i, isDigit)
	return end == len(s) || strings.IndexByte("/?#,;)]}\"'`<>", s[end]) >= 0 || spaceAt(s, end) > 0
}

// hidePasswords hides the password of scheme://user:password@host, which may have /, : and @ in it when the app did
// not encode it.
func hidePasswords(s string) string {
	seek := seeker{text: s}
	var b strings.Builder
	last, end := 0, 0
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
		sign := seek.next("@", start)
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
	return rest(&b, s, last)
}

// maxSpaced is how far the @ may be from the start of a password with a space in it, in characters.
const maxSpaced = 100

// spacedPassword is where a password with a space in it ends, which only a wrong address has: at the @, near and on the
// same line. -1 when there is none.
func spacedPassword(s string, start int) int {
	near := s[start:min(len(s), start+maxSpaced*utf8.UTFMax+1)]
	end := strings.IndexAny(near, "\n\"'`<>@")
	if end < 0 || near[end] != '@' || !atMost(near[:end], maxSpaced) {
		return -1
	}
	return start + end
}

// atMost says whether the text has at most that many characters.
func atMost(s string, most int) bool {
	return len(s) <= most || (len(s) <= most*utf8.UTFMax && utf8.RuneCountInString(s) <= most)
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
	return rest(&b, s, last)
}

// ----- the row -----

// How far things are from each other, in characters: the columns of a key from its value (Key (email)=(), the type from
// the start of a sentence that names one (for type integer: "), and how long what may be a word or a name is.
const (
	maxColumns = 1000
	maxType    = 300
	maxName    = 300
	maxCode    = 2000 // Prisma writes lines of the app's code between the two
)

// sentence is one of the databases'. After start come the value or, when there is then, a type and it; and quote is what
// opens the value, which a text written with %q may have escaped. end is where the value ends, or -1 when it is not one.
type sentence struct {
	sign  uint16 // a character every one of these texts has
	start string
	then  string
	// how far then may be from start, in characters: maxType when it is not said
	within int
	quote  byte
	end    func(s *seeker, from int) int
}

var sentences = []sentence{
	// Postgres, in any language of the server: Key (email)=(ana@example.com) already exists.
	{sign: hasParenthesis, start: ")=(", end: keyEnd},
	{sign: hasParenthesis, start: "Failing row contains (", end: rowEnd},
	{sign: hasDoubleQuote, start: "invalid input syntax for ", then: ": ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "invalid input value for ", then: ": ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "malformed array literal: ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "malformed record literal: ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "field value out of range: ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "value ", quote: '"', end: upTo(`" is out of range`, `\" is out of range`)},
	{sign: hasDoubleQuote, start: " at or near ", quote: '"', end: unless(isWordOrSigns, nearEnd)},
	{sign: hasDoubleQuote, start: "column ", quote: '"', end: unlessName(upTo(`" does not exist`, `\" does not exist`))},
	// SQLite
	{sign: hasDoubleQuote, start: "near ", quote: '"', end: unless(isWordOrSigns, upTo(`": syntax error`, `\": syntax error`))},
	{sign: hasDoubleQuote, start: "unrecognized token: ", quote: '"', end: toLast(`"`)},
	// MySQL and MariaDB
	{sign: hasQuote, start: "Duplicate entry ", quote: '\'', end: entryEnd},
	{sign: hasQuote, start: "Truncated incorrect ", then: " value: ", quote: '\'', end: toLast("'")},
	{sign: hasQuote, start: " value: ", quote: '\'', end: upTo("' for column", "' for function")},
	{sign: hasQuote, start: " near ", quote: '\'', end: upTo("' at line ")},
	// SQL Server
	{sign: hasParenthesis, start: "The duplicate key value is (", end: orRest(").")},
	{sign: hasQuote, start: "varchar value ", quote: '\'', end: upTo("' to data type")},
	{sign: hasQuote, start: "Truncated value: ", quote: '\'', end: toLast("'")},
	// Oracle
	{sign: hasParenthesis, start: "row with column values (", end: toLast(")")},
	// MongoDB
	{sign: hasBrace, start: "dup key: {", end: toLast("}")},
	// what a library adds: Drizzle's and SQLAlchemy's parameters
	{sign: hasLine, start: "\nparams: ", end: theRest},
	{sign: hasBackslash, start: `\nparams: `, end: theRest},
	{sign: hasBracket, start: "[parameters: ", end: toLast("]")},
	// Go, about an address it could not read
	{sign: hasDoubleQuote, start: "invalid port ", quote: '"', end: upTo(`" after host`, `\" after host`)},
	{sign: hasDoubleQuote, start: "invalid URL escape ", quote: '"', end: toLast(`"`)},
	// Postgres, a value that does not fit its format
	{sign: hasDoubleQuote, start: "invalid value ", quote: '"', end: upTo(`" for "`, `\" for \"`)},
	// Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
	{sign: hasColon, start: "Bad value for type ", then: " : ", end: toLineEnd},
	{sign: hasColon, start: "Bad value for type timestamp/date/time: ", end: toLineEnd},
	{sign: hasQ, start: " started at position ", then: " in SQL ", end: orRest(". Expected ")},
	// Laravel writes the values in the statement with no quotes: the whole of it goes
	{sign: hasParenthesis, start: " (Connection: ", then: ", SQL: ", end: toLastOfText},
	{sign: hasParenthesis, start: " (SQL: ", end: toLastOfText},
	// more of Postgres
	{sign: hasDoubleQuote, start: "role ", quote: '"', end: unlessName(upTo(`" does not exist`, `\" does not exist`))},
	{sign: hasDoubleQuote, start: "database ", quote: '"', end: unlessName(upTo(`" does not exist`, `\" does not exist`))},
	{sign: hasDoubleQuote, start: "relation ", quote: '"', end: unlessName(upTo(`" does not exist`, `\" does not exist`))},
	{sign: hasDoubleQuote, start: "invalid value for parameter ", then: ": ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: " in tsquery: ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "time zone ", quote: '"', end: upTo(`" not recognized`, `\" not recognized`)},
	// more of SQLite
	{sign: hasDoubleQuote, start: "no such column: ", quote: '"', end: unlessName(upTo(`" - should this be`, `\" - should this be`))},
	{sign: hasColon, start: "no such column: ", end: unlessNamed},
	{sign: hasQuote, start: "bad JSON path: ", quote: '\'', end: toLast("'")},
	// more of MySQL
	{sign: hasQuote, start: "XPATH syntax error: ", quote: '\'', end: toLast("'")},
	{sign: hasQuote, start: " can't be set to the value of ", quote: '\'', end: toLast("'")},
	{sign: hasQuote, start: "Unknown column ", quote: '\'', end: unlessName(upTo("' in '"))},
	{sign: hasQuote, start: "Unknown database ", quote: '\'', end: unlessName(toLast("'"))},
	// more of MongoDB
	{sign: hasQuote, start: "Failed to parse ", then: " ", quote: '\'', end: upTo("' in $convert")},
	{sign: hasQuote, start: "Error parsing date string ", quote: '\'', end: upTo("'; ")},
	{sign: hasDoubleQuote, start: "unrecognized time zone identifier: ", quote: '"', end: toLast(`"`)},
	{sign: hasBrace, start: " with non-numeric argument: {", end: toLast("}")},
	{sign: hasBrace, start: " of non-numeric type. {", end: upTo("} has the field ")},
	{sign: hasBrace, start: "Cannot create field ", then: " in element {", end: toLast("}")},
	{sign: hasColon, start: "unknown operator: ", end: unlessNamed},
	{sign: hasDollar, start: "Unknown expression ", end: unlessNamed},
	{sign: hasQuote, start: "no such command: ", quote: '\'', end: toLast("'")},
	// Redis, and its client for Python
	{sign: hasQuote, start: "unknown command ", quote: '\'', end: upTo("', with args beginning")},
	{sign: hasBacktick, start: "unknown command ", quote: '`', end: upTo("`, with args beginning")},
	{sign: hasQuote, start: "with args beginning with: ", quote: '\'', end: toLast("'")},
	{sign: hasBacktick, start: "with args beginning with: ", quote: '`', end: toLast("`")},
	{sign: hasQuote, start: "unknown subcommand ", quote: '\'', end: upTo("'. Try ")},
	{sign: hasQuote, start: " for CONFIG SET - ", quote: '\'', end: toLast("'")},
	{sign: hasQuote, start: "Error in ACL SETUSER modifier ", quote: '\'', end: upTo("': ")},
	{sign: hasQuote, start: "user_script:", then: " near ", quote: '\'', end: toLast("'")},
	{sign: hasParenthesis, start: "Command # ", then: " (", end: upTo(") of pipeline caused error")},
	// Prisma: the object of the call, with the values in it, up to the blank line
	{sign: hasBrace, start: "` invocation", then: "{\n", within: maxCode, end: orRest("\n\n")},
	{sign: hasBrace, start: "` invocation", then: `{\n`, within: maxCode, end: orRest(`\n\n`)},
}

func theRest(s *seeker, _ int) int { return len(s.text) }

// orRest goes up to the mark, or to the end of the text.
func orRest(mark string) func(*seeker, int) int {
	return func(s *seeker, from int) int { return s.next(mark, from) }
}

func toLineEnd(s *seeker, from int) int { return s.lineEnd(from) }

// toLastOfText goes up to the last parenthesis of the text.
func toLastOfText(s *seeker, from int) int {
	if at := strings.LastIndexByte(s.text[from:], ')'); at >= 0 {
		return from + at
	}
	return len(s.text)
}

// upTo goes up to the first of the marks. Without one, it is not a value.
func upTo(marks ...string) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		end := len(s.text)
		for _, mark := range marks {
			end = min(end, s.next(mark, from))
		}
		if end == len(s.text) {
			return -1
		}
		return end
	}
}

// toLast goes up to the last mark of the line.
func toLast(mark string) func(*seeker, int) int {
	return func(s *seeker, from int) int { return s.lastOfLine(mark, from) }
}

// unless is the same end, when what is there is a value, and not a word of SQL or the name of a column.
func unless(isKept func(string) bool, end func(*seeker, int) int) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		to := end(s, from)
		if to > from && atMost(s.text[from:to], maxName) && isKept(s.text[from:to]) {
			return -1
		}
		return to
	}
}

func unlessName(end func(*seeker, int) int) func(*seeker, int) int {
	return unless(querytext.IsName, end)
}

// unlessNamed is the rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
func unlessNamed(s *seeker, from int) int {
	text := s.text
	if from < len(text) && strings.IndexByte("\"'\\", text[from]) >= 0 {
		return -1
	}
	to := s.lineEnd(from)
	end := min(to, runOf(text, from, querytext.IsNameByte))
	if end == to {
		return -1
	}
	last := end // of what comes after the name
	if strings.HasPrefix(text[end:], "…") {
		last += len("…") - 1
	} else if strings.IndexByte("\"'\\)]},;:", text[end]) < 0 {
		return to
	}
	if querytext.Closes(text, last) {
		return -1
	}
	return to
}

// isWordOrSigns says whether a piece of the query is a word of SQL, or only signs.
func isWordOrSigns(s string) bool {
	isLetter := func(c byte) bool { return isLower(c|0x20) || c == '_' }
	isSign := func(c byte) bool { return !isAlnum(c) && c != '_' && c != '"' && c != '\'' }
	return runOf(s, 0, isLetter) == len(s) || runOf(s, 0, isSign) == len(s)
}

var keyMarks = upTo(") already exists", ") is not present in", ") is still referenced", ") conflicts with")

// keyEnd is the end of the value of a key, when what comes before it is a list of columns.
func keyEnd(s *seeker, from int) int {
	// only what is near: from the start of the text, each one would read it all again
	near := s.text[max(0, from-maxColumns*utf8.UTFMax):from]
	open := strings.LastIndex(near[:len(near)-len(")=(")], " (")
	if open < 0 || !atMost(near[open:], maxColumns) || strings.IndexByte(near[open:], '\n') >= 0 {
		return -1
	}
	if end := keyMarks(s, from); end >= 0 {
		return end
	}
	return s.lastOfLine(")", from)
}

// entryEnd is the end of a repeated value, which may have the sentence's own mark in it.
func entryEnd(s *seeker, from int) int {
	const mark = "' for key"
	if end := s.lastOfLine(mark, from); end < len(s.text) {
		return end
	}
	return s.next(mark, from)
}

// nearEnd is the quote that closes a piece of the query, which can have quotes of its own.
func nearEnd(s *seeker, from int) int {
	for i := from + 1; i < len(s.text); i++ {
		if s.text[i] != '"' {
			continue
		}
		if i+1 == len(s.text) || strings.IndexByte(`\),.:;']}`, s.text[i+1]) >= 0 || spaceAt(s.text, i+1) > 0 {
			return i
		}
	}
	return len(s.text)
}

// rowEnd is the parenthesis that closes a whole row: the one with nothing of the sentence after it.
func rowEnd(k *seeker, i int) int {
	s := k.text
	for ; i < len(s); i++ {
		if s[i] != ')' {
			continue
		}
		after := strings.TrimPrefix(s[i+1:], ".")
		if after == "" || strings.IndexByte("\n\"'\\]", after[0]) >= 0 {
			break
		}
	}
	return i
}

// valueStart is where the value of the sentence starts, from the end of its start on, or -1.
func (s *sentence) valueStart(seek *seeker, at int) int {
	text, i := seek.text, at
	if s.then != "" {
		i = seek.next(s.then, at) + len(s.then)
		if i > len(text) || !atMost(text[at:i], max(s.within, maxType)) {
			return -1
		}
	}
	if s.quote == 0 {
		return i
	}
	i = runOf(text, i, func(c byte) bool { return c == '\\' })
	if i == len(text) || text[i] != s.quote {
		return -1
	}
	return i + 1
}

func hideSentence(text string, s *sentence) string {
	seek := &seeker{text: text}
	var b strings.Builder
	last := 0
	for at := indexFrom(text, s.start, 0); at < len(text); at = indexFrom(text, s.start, at) {
		at += len(s.start)
		start := s.valueStart(seek, at)
		if start < 0 {
			continue
		}
		if end := s.end(seek, start); end > start {
			b.WriteString(text[last:start])
			b.WriteString(Redacted)
			last, at = end, end
		}
	}
	return rest(&b, text, last)
}

// postgresLabels start the lines of Postgres's, with the two spaces only it writes, in the languages of the server
// Fita's customers use; and lineLabels, the piece of the query, before the number of its line.
var (
	postgresLabels = []string{
		"DETAIL:  ", "DETALHE:  ", "DETALLE:  ", "CONTEXT:  ", "CONTEXTO:  ", "QUERY:  ", "CONSULTA:  ",
		"STATEMENT:  ", "COMANDO:  ", "SENTENCIA:  ",
	}
	lineLabels = []string{"LINE ", "LINHA ", "LINEA ", "LÍNEA "}
)

// afterLabel is where the text of a line of Postgres's starts, or -1 when the line is not one.
func afterLabel(s string, i int) int {
	if i == len(s) || strings.IndexByte("CDLQS", s[i]) < 0 {
		return -1
	}
	for _, label := range postgresLabels {
		if strings.HasPrefix(s[i:], label) {
			return i + len(label)
		}
	}
	for _, label := range lineLabels {
		if strings.HasPrefix(s[i:], label) {
			if end := numberEnd(s, i+len(label)); end > 0 && strings.HasPrefix(s[end:], ": ") {
				return end + len(": ")
			}
		}
	}
	return -1
}

// numberEnd is where the number of a line, of up to 9 digits, ends, or -1.
func numberEnd(s string, i int) int {
	end := runOf(s, i, isDigit)
	if end == i || end-i > 9 {
		return -1
	}
	return end
}

// endsLine says whether what starts there comes after a line of Postgres's: another label in capitals, what a library
// adds, or the stack.
func endsLine(s string, i int) bool {
	if i == len(s) {
		return false
	}
	switch c := s[i]; {
	case c == '[' || c == '(':
		return true
	case c == ' ' || c == '\t':
		at := runOf(s, i, func(c byte) bool { return c == ' ' || c == '\t' })
		return strings.HasPrefix(s[at:], "at ") || strings.HasPrefix(s[at:], "... ")
	case strings.HasPrefix(s[i:], "Caused by: "):
		return true
	}
	letters := 0
	for ; i < len(s); letters++ {
		r, size := utf8.DecodeRuneInString(s[i:])
		if (r < 'A' || r > 'Z') && !strings.ContainsRune("ÇÃÉÍ", r) {
			break
		}
		i += size
	}
	if letters < 4 || letters > 12 {
		return false
	}
	if strings.HasPrefix(s[i:], " ") {
		i = numberEnd(s, i+1)
	}
	return i > 0 && strings.HasPrefix(s[i:], ": ")
}

// maxLine is how much of a line is read to know that its value is already gone.
const maxLine = 2 * maxColumns

// hideLines hides the rest of Postgres's lines, up to the next label.
func hideLines(s string) string {
	seek := &seeker{text: s}
	var b strings.Builder
	last := 0
	open := false // inside a line of Postgres's, from last on
	for at := seek.lineEnd(0); at < len(s); at = seek.lineEnd(at + 1) {
		line := at + 1
		if s[at] == '\\' {
			line = at + len(`\n`)
		}
		if open {
			if !endsLine(s, line) {
				continue
			}
			b.WriteString(Redacted)
			last, open = at, false
		}
		if start := afterLabel(s, line); start > 0 && !valueGone(s[start:seek.lineEnd(start)]) {
			b.WriteString(s[last:start])
			last, open = start, true
		}
	}
	if open {
		b.WriteString(Redacted)
		return b.String()
	}
	return rest(&b, s, last)
}

// valueGone says whether the value of a line is already hidden. The sentence stays then: it says the constraint's
// columns.
func valueGone(s string) bool {
	line := s[:min(len(s), maxLine)]
	return strings.HasPrefix(line, Redacted) || strings.Contains(line, ")=("+Redacted) || strings.Contains(line, "contains ("+Redacted)
}
