// Package querytext takes the values out of the query of a database span (contract/driver_text.json, queries): the app
// writes some by hand, and some instrumentations put each parameter in the place of its placeholder. What the query does
// stays: the words, the names and the placeholders.
//
// It goes forward over the text, once, and an end that is not there takes everything up to the end.
package querytext

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"fita.sh/go/internal/secrets"
)

// The systems by how their name starts, as in the contract.
var (
	likeMySQL      = []string{"mysql", "mariadb", "bigquery", "gcp.bigquery", "neo4j"}
	plainBackslash = []string{
		"postgres", "sqlite", "mssql", "microsoft.sql_server", "oracle", "cockroachdb", "db2", "ibm.db2", "h2", "hsqldb",
		"derby",
	}
	documents = []string{"mongodb", "elasticsearch", "opensearch", "dynamodb", "aws.dynamodb", "couchdb"}
	commands  = []string{"redis", "valkey", "memcached"}
)

func startsWithAny(system string, names []string) bool {
	for _, name := range names {
		if strings.HasPrefix(system, name) {
			return true
		}
	}
	return false
}

// maxOut is when a query stops being read: the longest text the SDK sends, 32,768 characters, whatever their size.
const maxOut = 32 * 1024 * utf8.UTFMax

// maxName is how long a name is, at most, in characters.
const maxName = 300

func isDigit(c byte) bool  { return c >= '0' && c <= '9' }
func isLetter(c byte) bool { return c|0x20 >= 'a' && c|0x20 <= 'z' }
func isAlnum(c byte) bool  { return isDigit(c) || isLetter(c) || c == '_' }

// InWord says whether the byte is of a word: a letter, a digit, _ or a character that is not ASCII.
func InWord(c byte) bool { return isAlnum(c) || c >= utf8.RuneSelf }

// Closes says whether the quote at that place closes the value: right before a letter it is part of it ('O'Brien'),
// and nobody escaped it.
func Closes(text string, at int) bool {
	return at+1 >= len(text) || !InWord(text[at+1]) || startsWithSpace(text[at+1:])
}

// IsEscapeMark says whether the value between quotes that starts there is only a backslash, right after the word escape:
// like '%a%' escape '\'. It escapes no quote.
func IsEscapeMark(s string, from int, quote byte) bool {
	if byteAt(s, from) != '\\' || byteAt(s, from+1) != quote || byteAt(s, from+2) == quote {
		return false
	}
	before := s[max(0, from-70) : from-1]
	for range 20 {
		size := 0
		if r, wide := utf8.DecodeLastRuneInString(before); wide > 0 && IsSpace(r) {
			size = wide
		} else if n := len(before); n > 1 && before[n-2] == '\\' && strings.IndexByte("nrt", before[n-1]) >= 0 {
			size = 2
		}
		before = before[:len(before)-size]
	}
	const word = "escape"
	at := len(before) - len(word)
	return at >= 0 && strings.EqualFold(before[at:], word) && (at == 0 || (!isAlnum(before[at-1]) && before[at-1] != '$'))
}

// IsName says whether the text is a name, and not the value of who mixed up the quotes.
func IsName(text string) bool {
	if text == "" || len(text) > maxName {
		return false // a name is only ASCII
	}
	return run(text, 0, IsNameByte) == len(text)
}

// IsNameByte says whether the byte is of a name of a table or a column.
func IsNameByte(c byte) bool { return isAlnum(c) || strings.IndexByte(".$ -", c) >= 0 }

// run is where the run of bytes that starts at i ends.
func run(s string, i int, in func(byte) bool) int {
	for i < len(s) && in(s[i]) {
		i++
	}
	return i
}

// IsSpace says whether the character ends a word: a plain space, or one of contract/redact.json, in spaces.
func IsSpace(r rune) bool { return unicode.IsSpace(r) || r == 0xFEFF }

// charEnd is where the character that starts there ends.
func charEnd(s string, at int) int {
	_, size := utf8.DecodeRuneInString(s[at:])
	return at + size
}

func startsWithSpace(s string) bool {
	r, size := utf8.DecodeRuneInString(s)
	return size > 0 && IsSpace(r)
}

// endsWithSpace is the same for the end of a text: the last byte of an unusual space is not one of a word.
func endsWithSpace(s string) bool {
	r, size := utf8.DecodeLastRuneInString(s)
	return size > 0 && IsSpace(r)
}

func byteAt(s string, i int) byte {
	if i < 0 || i >= len(s) {
		return 0
	}
	return s[i]
}

// past is after the first mark from there on, or the end of the text.
func past(s, mark string, from int) int {
	if from < len(s) {
		if at := strings.Index(s[from:], mark); at >= 0 {
			return from + at + len(mark)
		}
	}
	return len(s)
}

// NumberEnd is the end of the number that starts there, with the letters stuck to it and the exponent's sign.
func NumberEnd(s string, at int) int {
	end := run(s, at+1, func(c byte) bool { return isAlnum(c) || c == '.' })
	hex := s[at] == '0' && byteAt(s, at+1)|0x20 == 'x'
	if sign := byteAt(s, end); s[end-1]|0x20 == 'e' && !hex && (sign == '+' || sign == '-') && isDigit(byteAt(s, end+1)) {
		return run(s, end+1, isDigit)
	}
	return end
}

// reader says where the piece that starts at a place ends and, when it is not to stay, what goes in its place.
type reader func(s string, at int) (end int, instead string)

func rewrite(s string, read reader) string {
	var b strings.Builder
	done := 0
	for at := 0; at < len(s) && b.Len()+at-done <= maxOut; {
		end, instead := read(s, at)
		if instead != "" {
			b.WriteString(s[done:at])
			b.WriteString(instead)
			done = end
		}
		at = end
	}
	if done == 0 {
		return s
	}
	b.WriteString(s[done:min(len(s), done+maxOut+utf8.UTFMax)])
	return b.String()
}

// What a backslash is in a text between quotes.
type backslash int

const (
	unknown backslash = iota // nobody said which database it is
	plain
	escapes
)

// textEnd is after the quote that closes the text that starts there.
func textEnd(s string, from int, quote byte, slash backslash) int {
	if IsEscapeMark(s, from, quote) {
		return from + 2
	}
	for i := from; i < len(s); i++ {
		next := byteAt(s, i+1)
		switch {
		case s[i] == '\\' && slash != plain:
			// where this text ends depends on the database
			if slash == unknown && next == quote {
				return len(s)
			}
			if slash == escapes || next == '\\' {
				i++
			}
		case s[i] != quote:
		case next == quote:
			i++
		case Closes(s, i):
			return i + 1
		}
	}
	return len(s)
}

// commentEnd is the end of a comment, which may have others inside it.
func commentEnd(s string, from int) int {
	depth := 1
	for i := from; i+1 < len(s); i++ {
		switch s[i : i+2] {
		case "/*":
			depth++
			i++
		case "*/":
			depth--
			i++
			if depth == 0 {
				return i + 1
			}
		}
	}
	return len(s)
}

// DollarTag is the end of the $$ or $tag$ that starts there, or the same place.
func DollarTag(s string, at int) int {
	end := at + 1
	if c := byteAt(s, end); InWord(c) && !isDigit(c) {
		end = run(s, end, InWord)
	}
	if byteAt(s, end) != '$' {
		return at
	}
	return end + 1
}

// isWordByte says whether the byte is of a word of a query.
func isWordByte(c byte) bool { return InWord(c) || c == '$' || c == '@' || c == '#' }

// WordEnd is the end of the word of a query that starts there. A space that is not ASCII ends it: the number after one is
// a value.
func WordEnd(s string, at int) int {
	for at < len(s) && isWordByte(s[at]) && (s[at] < utf8.RuneSelf || !startsWithSpace(s[at:])) {
		at++
	}
	return at
}

// sqlReader reads SQL, in the database's dialect.
func sqlReader(system, query string) reader {
	mysql, slash := startsWithAny(system, likeMySQL), unknown
	if mysql {
		slash = escapes
	} else if startsWithAny(system, plainBackslash) {
		slash = plain
	}
	// SQLite takes a text between double quotes, and GORM writes its values so
	var table Table
	table.Before(query, 0)
	isText := mysql || table.Quote == '`'
	return func(s string, at int) (int, string) {
		c, next, before := s[at], byteAt(s, at+1), byteAt(s, at-1)
		switch {
		case c == '\'' || (c == '"' && isText):
			return textEnd(s, at+1, c, slash), "?"
		case c == '"' || c == '`':
			size := strings.IndexByte(s[at+1:], c)
			if size < 0 {
				return len(s), "?"
			}
			if end := at + size + 2; size > 0 && !IsName(s[at+1:end-1]) {
				return end, "?"
			}
			return at + size + 2, ""
		case c == '-' && next == '-' && (!mysql || at+2 == len(s) || startsWithSpace(s[at+2:])):
			if mysql {
				return endOfLine(s, at), "-- ?"
			}
			return endOfLine(s, at), "--?"
		case c == '#' && mysql:
			return endOfLine(s, at), "#?"
		case c == '#' && isDigit(next): // #tmp1 is a name in SQL Server, and #7 is not in any
			return NumberEnd(s, at+1), "#?"
		case c == '/' && next == '*':
			end := commentEnd(s, at+2)
			if end >= at+4 && strings.HasSuffix(s[:end], "*/") {
				return end, "/*?*/"
			}
			return end, "/*?"
		case (c == '$' || c == '?' || (c == ':' && !InWord(before))) && isDigit(next):
			return run(s, at+1, isDigit), "" // a placeholder
		case c == '$':
			if tag := DollarTag(s, at); tag > at {
				return past(s, s[at:tag], tag), "?"
			}
		case isDigit(c):
			return NumberEnd(s, at), "?"
		case c == '.' && isDigit(next):
			// users.2fa: the name goes on
			if (InWord(before) && !endsWithSpace(s[:at])) || before == '"' || before == '`' || before == ']' {
				return WordEnd(s, at+1), ""
			}
			return NumberEnd(s, at), "?"
		}
		return wordEnd(s, at, slash)
	}
}

func endOfLine(s string, at int) int {
	if size := strings.IndexByte(s[at:], '\n'); size >= 0 {
		return at + size
	}
	return len(s)
}

// wordEnd is the end of a word, or of the text that the word is the prefix of: E'…', N'…', X'…', B'…', U&'…' and
// Oracle's q'[…]'.
func wordEnd(s string, at int, slash backslash) (int, string) {
	end := WordEnd(s, at)
	if end == at {
		return charEnd(s, at), ""
	}
	if end-at > 2 {
		return end, ""
	}
	word := strings.ToLower(s[at:end])
	if word == "u" && strings.HasPrefix(s[end:], "&'") {
		return textEnd(s, end+2, '\'', slash), "?"
	}
	if byteAt(s, end) != '\'' {
		return end, ""
	}
	switch word {
	case "e":
		return textEnd(s, end+1, '\'', escapes), "?"
	case "n", "x", "b":
		return textEnd(s, end+1, '\'', slash), "?"
	case "q", "nq":
		open, size := utf8.DecodeRuneInString(s[end+1:])
		closing := s[end+1 : end+1+size]
		if at := strings.IndexRune("[(<{", open); at >= 0 && size == 1 {
			closing = "])>}"[at : at+1]
		}
		return past(s, closing+"'", end+1+size), "?"
	}
	return end, ""
}

// documentReader reads a document, in JSON or almost: each text and each number goes, and the names of the fields stay.
// In a command of MongoDB the first field has the name of the collection, which stays too. operation is what the span
// says it does, when it says it.
func documentReader(isCommand bool, operation string) reader {
	isFirst := isCommand
	return func(s string, at int) (int, string) {
		c, next := s[at], byteAt(s, at+1)
		if c == '"' || c == '\'' {
			end := at + 1
			for end < len(s) && s[end] != c {
				if s[end] == '\\' {
					end++
				}
				end++
			}
			if end >= len(s) {
				return len(s), `"?"`
			}
			field := s[at+1 : end]
			end++
			isCommand := isFirst
			isFirst = false
			if !strings.HasPrefix(strings.TrimLeftFunc(s[end:], IsSpace), ":") || !IsName(field) {
				return end, `"?"`
			}
			if !isCommand || (operation != "" && operation != field) {
				return end, ""
			}
			if operation != "" && !isMongo(field) {
				return end, `"?"` // a command that is not one is what somebody sent
			}
			return collectionEnd(s, field, end), ""
		}
		switch {
		case c == '-' && isDigit(next):
			return NumberEnd(s, at+1), `"?"`
		case isDigit(c) || (c == '.' && isDigit(next)):
			return NumberEnd(s, at), `"?"`
		}
		if c != '{' && c != '[' && !startsWithSpace(s[at:]) {
			isFirst = false
		}
		return max(WordEnd(s, at), charEnd(s, at)), ""
	}
}

// collectionEnd is after the value of the command that ends at end, when it is the name of a collection, or end.
func collectionEnd(s, field string, end int) int {
	if !onCollection[strings.ToLower(field)] {
		return end
	}
	value, _ := strings.CutPrefix(strings.TrimLeftFunc(s[end:], IsSpace), ":")
	value = strings.TrimLeftFunc(value, IsSpace)
	if value == "" || (value[0] != '"' && value[0] != '\'') {
		return end
	}
	size := strings.IndexByte(value[1:], value[0])
	if size < 0 || !IsName(value[1:1+size]) {
		return end
	}
	return len(s) - len(value) + size + 2
}

// maxCommand is how long the name of a command is, at most.
const maxCommand = 30

// commandName is the end of the command that starts there, or the same place.
func commandName(s string, at int) int {
	if !isLetter(byteAt(s, at)) {
		return at
	}
	end := run(s, at, func(c byte) bool { return isAlnum(c) || c == '.' || c == '-' })
	if end-at > maxCommand {
		return at
	}
	return end
}

// isHiddenCommand says whether the line is only a known command and ? marks.
func isHiddenCommand(line string) bool {
	end := commandName(line, 0)
	return isRedis(line[:end]) && strings.ReplaceAll(line[end:], " ?", "") == ""
}

// hideArguments leaves the command, when it is one, and the start of its first argument (GET session:?).
func hideArguments(s string) string {
	hidden := len(s) <= maxOut
	for line := range strings.SplitSeq(s, "\n") {
		if !hidden {
			break
		}
		hidden = isHiddenCommand(line)
	}
	if hidden {
		return s
	}
	s = strings.TrimLeftFunc(s, IsSpace)
	end := commandName(s, 0)
	if !isRedis(s[:end]) || (end < len(s) && !startsWithSpace(s[end:])) {
		return "?"
	}
	name, arguments := s[:end], strings.TrimLeftFunc(s[end:], IsSpace)
	if arguments == "" {
		return name
	}
	prefix := run(arguments, 0, func(c byte) bool { return isLetter(c) || c == '_' || c == '-' })
	isPrefix := isLetter(arguments[0]) && prefix <= 40 && byteAt(arguments, prefix) == ':'
	if !isPrefix || strings.EqualFold(name, "auth") {
		return name + " ?"
	}
	return name + " " + arguments[:prefix+1] + "?"
}

// hideMongo is for a command of MongoDB written as a text: find users {…}, users.find({…}). What is not a command
// becomes ?.
func hideMongo(s string) string {
	start := strings.TrimLeftFunc(s, IsSpace)
	size := strings.IndexFunc(start, func(r rune) bool { return IsSpace(r) || r == '{' || r == '[' })
	if size < 0 {
		size = len(start)
	}
	if size == 0 {
		return s
	}
	name, _, _ := strings.Cut(start[:size], "(")
	if isMongo(name[strings.LastIndexByte(name, '.')+1:]) {
		return rewrite(s, documentReader(false, ""))
	}
	return "?" + rewrite(start[size:], documentReader(false, ""))
}

// Hide is the query without the values in it. system is the span's db.system.name, or db.system, and operation is its
// db.operation.name, or db.operation, when it has one.
func Hide(query, system, operation string) string {
	read := func(query string) string { return hide(query, system, operation) }
	return secrets.Around(query, secrets.Known{}, read, func(s string) string { return s }, "?")
}

// HideDocument is a command of MongoDB in JSON, or its reply, without the values in it; ok is false for one longer than
// what goes out, which was not read to its end. command is its name, when somebody says it.
func HideDocument(document, command string) (hidden string, ok bool) {
	hidden = hide(document, "mongodb", command)
	return hidden, len(hidden) <= maxOut
}

func hide(query, system, operation string) string {
	system = strings.ToLower(system)
	if startsWithAny(system, commands) {
		return hideArguments(query)
	}
	mongodb := strings.HasPrefix(system, "mongodb")
	start := strings.TrimLeftFunc(query, IsSpace)
	switch {
	case strings.HasPrefix(start, "{") || strings.HasPrefix(start, "["):
		return rewrite(query, documentReader(mongodb, operation))
	case mongodb:
		return hideMongo(query)
	case startsWithAny(system, documents):
		return rewrite(query, documentReader(false, ""))
	}
	return rewrite(query, sqlReader(system, query))
}

// hideWord is the text with the word as ?, where it is a whole one.
func hideWord(s, word string) string {
	var b strings.Builder
	done := 0
	for from := 0; ; {
		at := strings.Index(s[from:], word)
		if at < 0 {
			b.WriteString(s[done:])
			return b.String()
		}
		at += from
		from = at + len(word)
		if !InWord(byteAt(s, at-1)) && !InWord(byteAt(s, from)) {
			b.WriteString(s[done:at])
			b.WriteByte('?')
			done = from
		}
	}
}

// firstWord is the first word of a query.
func firstWord(query string) string {
	query = strings.TrimLeftFunc(query[:min(len(query), maxOut)], IsSpace)
	if end := strings.IndexFunc(query, IsSpace); end >= 0 {
		return query[:end]
	}
	return query
}

// HideSpan takes the values out of the query and of the operation in the attributes, and gives the name of the span
// without them: some instrumentations name the span after the beginning of the query.
func HideSpan(name string, attributes map[string]any) string {
	said, ok := attributes["db.system.name"]
	if !ok {
		said = attributes["db.system"]
	}
	system, _ := said.(string)
	system = strings.ToLower(system)
	isText := func(key string) bool { _, ok := attributes[key].(string); return ok }

	var isKnown func(string) bool
	isRedisLike := startsWithAny(system, commands)
	if isRedisLike {
		isKnown = isRedis
	} else if strings.HasPrefix(system, "mongodb") {
		isKnown = isMongo
	}
	var operations []string
	operation := ""
	if isKnown != nil {
		for _, key := range []string{"db.operation.name", "db.operation"} {
			if isText(key) {
				operations = append(operations, key)
			}
		}
		if len(operations) > 0 {
			operation = attributes[operations[0]].(string)
		}
	}

	// a command nobody knows is what somebody sent, and goes to the operation and to the name
	var unknown []string
	seen := map[string]bool{"": true, "?": true}
	know := func(word string) {
		if !seen[word] {
			seen[word] = true
			if !isKnown(word) {
				unknown = append(unknown, word)
			}
		}
	}
	for _, key := range operations {
		for word := range strings.FieldsFuncSeq(attributes[key].(string), IsSpace) {
			know(word)
		}
	}
	has, written := false, strings.ContainsAny(name, `'"`)
	for _, key := range []string{"db.query.text", "db.statement"} {
		if query, ok := attributes[key].(string); ok {
			has = true
			written = written || strings.HasPrefix(query, name)
			if isRedisLike {
				know(firstWord(query))
			}
			attributes[key] = Hide(query, system, operation)
		}
	}
	if (has || len(operations) > 0) && written {
		name = Hide(name, system, operation)
	}
	for _, word := range unknown {
		for _, written := range []string{word, strings.ToUpper(word), strings.ToLower(word)} {
			name = hideWord(name, written)
			for _, key := range operations {
				attributes[key] = hideWord(attributes[key].(string), written)
			}
		}
	}
	return name
}

// Table is where a statement names its first table, and what comes before the name: a quote, or something else.
type Table struct {
	At    int // the word before the name, or the end of the text
	Quote byte
	read  bool
}

// Before looks for the next one from there on. It only goes forward, and what was found is not looked for again.
func (t *Table) Before(s string, from int) {
	if t.read && t.At >= from {
		return
	}
	t.read, t.Quote = true, 0
	for t.At = from; t.At < len(s); t.At++ {
		if !strings.ContainsRune("fiujt", rune(s[t.At]|0x20)) || (t.At > 0 && isASCIIWord(s[t.At-1])) {
			continue
		}
		for _, word := range []string{"from", "into", "update", "join", "table"} {
			end := t.At + len(word)
			if end > len(s) || !strings.EqualFold(s[t.At:end], word) {
				continue
			}
			name := gapEnd(s, end)
			if name == end || name == len(s) {
				continue
			}
			if t.Quote = quoteAt(s, name); word == "update" && quoteAt(s, updateEnd(s, name)) == '`' {
				t.Quote = '`'
			}
			return
		}
	}
}

// The words that MySQL, SQLite and Postgres take between the update and its table, and those after an or.
var (
	UpdateWords = []string{"low_priority", "ignore", "only"}
	OrWords     = []string{"abort", "fail", "ignore", "replace", "rollback"}
)

// updateEnd is after those words, up to two of them, or the same place.
func updateEnd(s string, at int) int {
	for range 2 {
		end := wordOf(s, at, UpdateWords)
		if end == at {
			if or := wordOf(s, at, []string{"or"}); or > at {
				if end = wordOf(s, or, OrWords); end == or {
					return at
				}
			}
		}
		at = end
	}
	return at
}

// wordOf is what comes after the word that is there and the space after it, or the same place.
func wordOf(s string, at int, words []string) int {
	for _, word := range words {
		if end := at + len(word); end <= len(s) && strings.EqualFold(s[at:end], word) {
			if gap := gapEnd(s, end); gap > end {
				return gap
			}
		}
	}
	return at
}

// quoteAt is the byte there, or the one after a backslash.
func quoteAt(s string, at int) byte {
	if c := byteAt(s, at); c != '\\' {
		return c
	}
	return byteAt(s, at+1)
}

// gapEnd is after the spaces there, up to 20.
func gapEnd(s string, at int) int {
	for range 20 {
		at += gapAt(s, at)
	}
	return at
}

func isASCIIWord(c byte) bool {
	return c < utf8.RuneSelf && isWordByte(c) && c != '$' && c != '@' && c != '#'
}

// gapAt is the size of the space there, a real one or one written out, or 0.
func gapAt(s string, i int) int {
	if byteAt(s, i) == '\\' && strings.IndexByte("nrt", byteAt(s, i+1)|0x20) >= 0 {
		return 2
	}
	if i >= len(s) || !startsWithSpace(s[i:]) {
		return 0
	}
	_, size := utf8.DecodeRuneInString(s[i:])
	return size
}
