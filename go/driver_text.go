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
	"regexp"
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
	"fita.sh/go/internal/secrets"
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
func hideDriverText(text string, k known) string {
	return keepBoth(secrets.HidePasswords(text), elixirEdits, func(text string, isElixir bool) string {
		return keepBoth(text, commandEdits, func(text string, isCommand bool) string {
			return hideStatementsAndSentences(text, k, isElixir || isCommand)
		})
	})
}

func hideStatementsAndSentences(text string, k known, hasLog bool) string {
	if !k.query {
		return hideKnown(text, k, hasLog)
	}
	// a text that is only a row goes first: a value in it could be taken for the start of a query
	if row, ok := hideRow(text); ok {
		return row
	}
	return hideOpening(hideKnown(text, k, hasLog))
}

// hideKnown hides the values of the queries and of the sentences, with what is known of the text.
//
// What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
// certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one after
// the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
func hideKnown(text string, k known, hasLog bool) string {
	inOrder := hideInOrder(text, k)
	// most texts have neither a value nor a statement, and are read once
	if inOrder == text && firstWord(text, 0) == len(text) {
		return text
	}
	hasLog = hasLog || inOrder != text
	return hideAny(text, func(s string) []reading {
		mysql := &dialect{text: s, read: k.mysql, mysql: k.mysql}
		left := inOrder
		if s != text {
			left = hideInOrder(s, k)
		}
		told := hideSentences(s, 0)
		readings := []reading{
			{s, left},
			{s, hideStatements(s, mysql, nil)},
			{s, hideBeforeError(s, mysql, nil, true)},
			{s, told},
			{s, hidePgx(s)},
			{s, hideQueryLeads(s, k, mysql)},
			{s, hideEachStatement(s, k, mysql, hasLog)},
		}
		// as though the statements with more words before the table were not any: what follows them may be read otherwise
		if blank := blankWords(s); blank != s {
			readings = append(readings, reading{blank, hideInOrder(blank, k)})
		}
		// a value in a sentence may have "params: [" in it, which takes what is after it, a query with values too
		if blank := blankHidden(s, told); blank != s {
			readings = append(readings, reading{blank, hideInOrder(blank, k)})
		}
		// in standard SQL a backslash escapes nothing: the quote after it closes the value
		if standard := strings.ReplaceAll(s, `\'`, "x'"); standard != s {
			readings = append(readings,
				reading{standard, hideInOrder(standard, k)},
				reading{standard, hideStatements(standard, mysql, nil)},
				reading{standard, hideBeforeError(standard, mysql, nil, true)},
				reading{standard, hideEachStatement(standard, k, mysql, hasLog)},
			)
			if both := blankWords(standard); both != standard {
				readings = append(readings, reading{both, hideInOrder(both, k)})
			}
		}
		return readings
	})
}

// hideInOrder is all the rules, one after the other. Knowing the logger never hides less: its rules read what is left of
// the text after all the others.
func hideInOrder(text string, k known) string {
	if k.query {
		others := k
		others.query = false
		text = hideOnce(text, others)
	}
	return hideOnce(text, k)
}

func hideOnce(text string, k known) string {
	has := signsOf(text)
	mysql := &dialect{text: text, read: k.mysql, mysql: k.mysql}
	// What comes first is what the text is: a query in the value of a sentence is not one, nor a sentence in the value of a
	// query. So a query after a sentence waits for the sentences before it.
	first := &sequence{}
	text = hideQueries(text, has, k, mysql, first)
	if first.rest > 0 {
		text = hideQueries(hideSentences(text, first.rest), has, k, mysql, nil)
	}
	text = hideSentences(text, 0)
	if signsOf(text)&(hasLine|hasBackslash) != 0 {
		text = hideLines(text)
	}
	return text
}

// hideQueries hides the values of the queries in the text, up to the first one that comes after a sentence.
func hideQueries(text string, has uint16, k known, mysql *dialect, first *sequence) string {
	// before anything reads the statement in it as one of a sentence
	if has&(hasBrace|hasBracket) != 0 {
		text = hideQueryObjects(text, mysql, first)
	}
	if has&(hasColon|hasBracket|hasDash) != 0 {
		text = hideStatements(text, mysql, first)
	}
	if has&hasBracket != 0 {
		text = hidePgx(text)
	}
	return hideQueryLog(text, k, mysql, first)
}

// hideSentences hides the values in the sentences of the databases, in the ones that start before the last bytes, that many.
func hideSentences(text string, after int) string {
	if strings.Contains(text, "failingDocumentId") || strings.Contains(text, "consideredValue") {
		text = hideConsidered(text, after)
	}
	if strings.Contains(text, notAddress) {
		text = hideNotAddress(text, after)
	}
	has := signsOf(text)
	for i := range sentences {
		if s := &sentences[i]; has&s.sign != 0 && strings.Contains(text, s.start) {
			text = hideSentence(text, s, after)
		}
	}
	return text
}

// sequence says of a query whether a sentence of a driver starts before it. The query may be in the value the sentence
// repeats, which whoever fills in a form chooses. A nil one says that none does.
type sequence struct {
	// rest is the size of what comes after the first of those queries, in the text where it is the largest
	rest int
}

// of is for the queries of one text, in order: whether a sentence starts from a place on, and before the query.
func (o *sequence) of(s string) func(from, query int) bool {
	if o == nil {
		return func(int, int) bool { return false }
	}
	next := -1
	var starts []string
	seek := &seeker{text: s}
	line := len(s)
	return func(from, query int) bool {
		if next < 0 {
			for i := range sentences {
				if strings.Contains(s, sentences[i].start) {
					starts = append(starts, sentences[i].start)
				}
			}
			starts = append(starts, "failingDocumentId", "consideredValue")
			// Python's, whose value comes before it: from the start of its line
			if at := strings.Index(s, notAddress); at >= 0 {
				line = strings.LastIndexByte(s[:at], '\n') + 1
			}
		}
		if next < from {
			if next = line; line < from {
				next = len(s)
			}
			for _, start := range starts {
				next = min(next, seek.next(start, from))
			}
		}
		if next >= query {
			return false
		}
		o.rest = max(o.rest, len(s)-query)
		return true
	}
}

// seeker looks for marks in one text, always forward: a mark already found further on, or that is in no other place,
// is not looked for again. Without this, a text with the same beginning thousands of times would be read to the end
// each time.
type seeker struct {
	text  string
	found map[string]int
	quote ahead // the quote that closes a piece of the query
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

// atMost says whether the text has at most that many characters.
func atMost(s string, most int) bool {
	return len(s) <= most || (len(s) <= most*utf8.UTFMax && utf8.RuneCountInString(s) <= most)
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
	{sign: hasBracket, start: "[parameters: ", end: toLastWritten("]")},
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
	{sign: hasParenthesis, start: " (Connection: ", then: ", SQL: ", end: toLastOf(')')},
	{sign: hasParenthesis, start: " (SQL: ", end: toLastOf(')')},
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
	// a number that does not fit, with the expression around it, in MySQL
	{sign: hasQuote, start: " value is out of range in ", quote: '\'', end: toLast("'")},
	// what Postgres says of a JSON, without the label of its line
	{sign: hasDoubleQuote, start: "Token ", quote: '"', end: upTo(`" is invalid`, `\" is invalid`)},
	{sign: hasDoubleQuote, start: "Expected end of input, but found ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: `Expected array element or "]", but found `, quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: `Expected "," or "]", but found `, quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: `Expected ":", but found `, quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "Expected JSON value, but found ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: "Expected string, but found ", quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: `Expected string or "}", but found `, quote: '"', end: toLast(`"`)},
	{sign: hasDoubleQuote, start: `Expected "," or "}", but found `, quote: '"', end: toLast(`"`)},
	{sign: hasColon, start: "JSON data, line ", then: ": ", end: toLineEnd},
	// asyncpg, which cuts the value: $1: 'ana' ('str' object cannot be interpreted as an integer)
	{sign: hasParenthesis, start: "invalid input for query argument $", then: ": ", end: toReason},
	// pgx, a value of a type the parameter does not take
	{sign: hasParenthesis, start: "unable to encode ", end: toFormat},
	{sign: hasQuote, start: "invalid UUID ", quote: '\'', end: toLast("'")},
	{sign: hasDoubleQuote, start: "invalid UUID ", quote: '"', end: toLast(`"`)},
	// a piece of the statement, in a database that says nothing after it
	{sign: hasDoubleQuote, start: "near ", quote: '"', end: nearQuoteEnd},
	// MongoDB, the query it could not run
	{sign: hasColon, start: "error processing query: ", then: "Tree: ", within: maxCode, end: orRest("\nSort: ", `\nSort: `, " planner returned error")},
	// Hibernate's parameters, and what it read
	{sign: hasBracket, start: "binding parameter ", then: "- [", end: toLastOf(']')},
	{sign: hasBracket, start: "extracted value ", then: "-> [", end: toLastOf(']')},
	{sign: hasBracket, start: "extracted value ", then: "- [", end: toLastOf(']')},
	// EF Core's
	{sign: hasBracket, start: "[Parameters=[", end: toCommandType},
	// TypeORM's and Drizzle's, when the query is in a text of its own
	{sign: hasBracket, start: "-- PARAMETERS: [", end: toLast("]")},
	{sign: hasBracket, start: "-- params: [", end: toLast("]")},
	// knex's
	{sign: hasBracket, start: "bindings: [", end: knexUID},
	{sign: hasBracket, start: `bindings":[`, end: knexUID},
	{sign: hasBracket, start: `bindings\":[`, end: knexUID},
	// Prisma: the object of the call, with the values in it, up to the blank line
	{sign: hasBrace, start: "` invocation", then: "{\n", within: maxCode, end: orRest("\n\n")},
	{sign: hasBrace, start: "` invocation", then: `{\n`, within: maxCode, end: orRest(`\n\n`)},
}

func theRest(s *seeker, _ int) int { return len(s.text) }

// orRest goes up to the first of the marks, or to the end of the text.
func orRest(marks ...string) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		end := len(s.text)
		for _, mark := range marks {
			end = min(end, s.next(mark, from))
		}
		return end
	}
}

func toLineEnd(s *seeker, from int) int { return s.lineEnd(from) }

// toLastOf goes up to the last of a sign in the text.
func toLastOf(sign byte) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		if at := strings.LastIndexByte(s.text[from:], sign); at >= 0 {
			return from + at
		}
		return len(s.text)
	}
}

// toCommandType goes up to the last end mark of the line, because a value may have one, or to the first one further on.
// With none, the text was cut, and it goes to the end, unless EF Core hid the values itself: @p='?'.
func toCommandType(s *seeker, from int) int {
	const mark = "], CommandType='"
	next := s.next(mark, from)
	if next < len(s.text) {
		if at := strings.LastIndex(s.text[from:s.next("\n", from)], mark); at >= 0 {
			return from + at
		}
		return next
	}
	if hiddenByEF.MatchString(s.text[from:]) {
		return -1
	}
	return len(s.text)
}

var hiddenByEF = regexp.MustCompile(`^(?:@?\w{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?)+\]`)

// knexUID is the bracket right before what only knex writes next.
func knexUID(s *seeker, from int) int {
	uid := s.next("__knexQueryUid", from)
	// with no bracket between the two, looking back for each one would read the text again
	if uid == len(s.text) || s.next("]", from) >= uid {
		return -1
	}
	if at := strings.LastIndexByte(s.text[from:uid], ']'); at >= 0 {
		return from + at
	}
	return -1
}

// upTo goes up to the first of the marks. Without one, it is not a value.
func upTo(marks ...string) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		if end := orRest(marks...)(s, from); end < len(s.text) {
			return end
		}
		return -1
	}
}

// toLast goes up to the last mark of the line.
func toLast(mark string) func(*seeker, int) int {
	return func(s *seeker, from int) int { return s.lastOfLine(mark, from) }
}

// toLastWritten is the same where the value is written with its line breaks as \n, and only a real one ends the line.
func toLastWritten(mark string) func(*seeker, int) int {
	return func(s *seeker, from int) int {
		if at := strings.LastIndex(s.text[from:s.next("\n", from)], mark); at >= 0 {
			return from + at
		}
		return len(s.text)
	}
}

// toFormat goes up to where pgx says the format of the value, for the last time in the line: the value may say it too.
func toFormat(s *seeker, from int) int {
	line := s.text[from:s.next("\n", from)]
	at := max(strings.LastIndex(line, " into binary format for "), strings.LastIndex(line, " into text format for "))
	if at < 0 {
		return -1
	}
	return from + at
}

const notAddress = " does not appear to be an IPv4 or IPv6 "

// hideNotAddress hides the value in Python's 'ana' does not appear to be an IPv4 or IPv6 interface, where it comes before
// the sentence.
func hideNotAddress(s string, after int) string {
	var b strings.Builder
	last := 0
	for from, at := 0, indexFrom(s, notAddress, 0); at < len(s); at = indexFrom(s, notAddress, from) {
		line := from + strings.LastIndexByte(s[from:at], '\n') + 1
		from = at + len(notAddress)
		// asyncpg's, whose sentence has the value twice
		if strings.Contains(s[line:at], "invalid input for query argument $") {
			continue
		}
		start, end := at, at
		for start > line && isDigit(s[start-1]) {
			start--
		}
		if start == at && at > line && (s[at-1] == '"' || s[at-1] == '\'') {
			// the first quote of the line that opens a value: this one may have others inside
			end = at - 1
			for start = line; start < end && !opensValue(s, line, start, s[end]); start++ {
			}
			start++
		}
		if start < end && start <= len(s)-after {
			b.WriteString(s[last:start])
			b.WriteString(Redacted)
			last = end
		}
	}
	return rest(&b, s, last)
}

// opensValue says whether the quote opens a value there: not in the middle of a word, but after the b of Python's bytes.
func opensValue(s string, line, at int, quote byte) bool {
	if s[at] != quote {
		return false
	}
	if at > line && s[at-1] == 'b' {
		at--
	}
	return at == line || !isWordChar(s[at-1])
}

// toReason goes up to what asyncpg says is wrong with the value, which may repeat it.
func toReason(s *seeker, from int) int {
	if at := strings.LastIndex(s.text[from:s.next("\n", from)], notAddress); at >= 0 {
		return from + at
	}
	return toLastWritten(" (")(s, from)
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
	s.quote.starts = closesPiece
	return s.quote.next(s.text, from+1)
}

func closesPiece(s string, at int) bool {
	return s[at] == '"' && (at+1 == len(s) || strings.IndexByte(`\),.:;']}`, s[at+1]) >= 0 || spaceAt(s, at+1) > 0)
}

// nearQuoteEnd is the same for a piece with a value in it, which a single quote says.
func nearQuoteEnd(s *seeker, from int) int {
	end := nearEnd(s, from-1)
	if s.next("'", from) < end {
		return end
	}
	return -1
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

func hideSentence(text string, s *sentence, after int) string {
	seek := &seeker{text: text}
	var b strings.Builder
	last := 0
	for at := indexFrom(text, s.start, 0); at < len(text)-after; at = indexFrom(text, s.start, at) {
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

// hideConsidered hides what MongoDB says in errInfo of a document that does not pass the collection's validation: its id
// and the value it had.
func hideConsidered(s string, after int) string {
	var b strings.Builder
	last := 0
	for at := 0; at < len(s); {
		name := min(indexFrom(s, "failingDocumentId", at), indexFrom(s, "consideredValue", at))
		at = name + 1
		if start := consideredStart(s, name); start > 0 && start < len(s) && start <= len(s)-after {
			end, _ := secrets.HideValue(s, start, ",}])\r\n")
			if end > start {
				b.WriteString(s[last:start])
				b.WriteString(Redacted)
				last, at = end, end
			}
		}
	}
	return rest(&b, s, last)
}

// consideredStart is where the value of the field whose name starts there starts, or 0.
func consideredStart(s string, name int) int {
	at := min(len(s), name+runOf(s[name:], 0, isAlnum))
	at = spacesEnd(s, at+len(secrets.QuoteAt(s, at)), 20)
	switch {
	case strings.HasPrefix(s[at:], "=>"):
		at += 2
	case strings.HasPrefix(s[at:], ":") || strings.HasPrefix(s[at:], "="):
		at++
	default:
		return 0
	}
	return spacesEnd(s, at, 20)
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
			end := numberEnd(s, i+len(label))
			if strings.HasPrefix(s[i+len(label):], Redacted) {
				end = i + len(label) + len(Redacted) // the number went with a statement's
			}
			if end > 0 && strings.HasPrefix(s[end:], ": ") {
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
